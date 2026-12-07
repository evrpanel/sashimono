#include "hp_manager.hpp"
#include "crypto.hpp"
#include "util/util.hpp"
#include "sqlite.hpp"
#include <cctype>
#include <cstdio>

namespace hp
{
    // Keep track of the ports of the most recent hp instance.
    ports last_assigned_ports;

    resources instance_resources;

    // This is defaults to true because it initialize last assigned ports when a new instance is created if there is no vacant ports available.
    bool last_port_assign_from_vacant = true;

    constexpr int FILE_PERMS = 0644;

    sqlite3 *db = NULL;    // Database connection for hp related sqlite stuff.
    sqlite3 *db_mb = NULL; // Database connection for messageboard related sqlite stuff.

    // Vector keeping vacant ports from destroyed instances.
    std::vector<ports> vacant_ports;

    bool is_shutting_down = false;

    conf::ugid contract_ugid;
    constexpr int CONTRACT_USER_ID = 10000;
    constexpr int CONTRACT_GROUP_ID = 0;

    // We instruct the demon to restart the container automatically once the container exits except manually stopping.
    // We keep docker logs at size limit of 10mb, We only need these logs for docker instance failure debugging since all other logs are kept in files.
    // For the local log driver compression, minimum max-file should be 2. So we keep two logs each max-size is 5mb
    constexpr const char *DOCKER_RUN_CONTRACT = " run /contract";
    // Root-owned per-instance metadata directory written by user-install.sh (outside the tenant's home directory).
    constexpr const char *USERS_META_DIR = "/etc/sashimono/users/";
    constexpr const char *CONTAINER_SETTINGS_FILE = "/container.cfg";
    constexpr const char *ENV_VARS_FILE = "/env.vars";

    // Error codes used in create and initiate instance.
    constexpr const char *DB_READ_ERROR = "db_read_error";
    constexpr const char *DB_WRITE_ERROR = "db_write_error";
    constexpr const char *USER_INSTALL_ERROR = "user_install_error";
    constexpr const char *USER_UNINSTALL_ERROR = "user_uninstall_error";
    constexpr const char *INSTANCE_ERROR = "instance_error";
    constexpr const char *CONF_READ_ERROR = "conf_read_error";
    constexpr const char *CONTAINER_CONF_ERROR = "container_conf_error";
    constexpr const char *CONTAINER_START_ERROR = "container_start_error";
    constexpr const char *CONTAINER_UPDATE_ERROR = "container_update_error";
    constexpr const char *CONTAINER_DESTROY_ERROR = "container_destroy_error";
    constexpr const char *NO_CONTAINER = "no_container";
    constexpr const char *DUP_CONTAINER = "dup_container";
    constexpr const char *MAX_ALLOCATION_REACHED = "max_alloc_reached";
    constexpr const char *CONTRACT_ID_INVALID = "contractid_bad_format";
    constexpr const char *DOCKER_IMAGE_INVALID = "docker_image_invalid";
    constexpr const char *DOCKER_CONTAINER_NOT_FOUND = "container_not_found";
    constexpr const char *INSTANCE_ALREADY_EXISTS = "instance_already_exists";

    // Cgroup check related constants.
    constexpr const char *CGROUP_ROOT_DIR = "/sys/fs/cgroup";
    constexpr const char *CGROUP_V2_CONTROLLERS = "/sys/fs/cgroup/cgroup.controllers";
    constexpr const char *CGROUP_V2_CPU_REGEXP = "(^|\\s)cpu(\\s|$)";
    constexpr const char *CGROUP_V2_MEM_REGEXP = "(^|\\s)memory(\\s|$)";

    // Cgrules check related constants (cgroup v1).
    constexpr const char *CGRULE_ACTIVE = "service=$(grep \"ExecStart.*=.*/cgrulesengd$\" /etc/systemd/system/*.service | head -1 | awk -F : ' { print $1 } ') && [ ! -z $service ] && systemctl is-active $(basename $service)";
    constexpr const char *CGRULE_CPU_DIR = "/sys/fs/cgroup/cpu";
    constexpr const char *CGRULE_MEM_DIR = "/sys/fs/cgroup/memory";
    constexpr const char *CGRULE_CONF = "/etc/cgrules.conf";
    constexpr const char *CGRULE_REGEXP = "(^|\n)(\\s*)@sashiuser(\\s+)cpu,memory(\\s+)\%u-cg(\\s*)($|\n)";
    constexpr const char *REBOOT_FILE = "/run/reboot-required.pkgs";
    constexpr const char *REBOOT_REGEXP = "(^|\n)(\\s*)sashimono(\\s*)($|\n)";

    /**
     * Initialize hp related environment.
     */
    int init()
    {
        // First, check whether system is ready to start.
        if (!system_ready())
            return -1;

        const std::string db_path = conf::ctx.data_dir + "/sa.sqlite";
        if (sqlite::open_db(db_path, &db, true) == -1 ||
            sqlite::initialize_hp_db(db) == -1)
        {
            LOG_ERROR << "Error preparing database in " << db_path;
            return -1;
        }

        // Populate the vacant ports vector with vacant ports of destroyed containers.
        get_vacant_ports_list(vacant_ports);
        // Calculate the resources per instance.
        instance_resources.cpu_us = conf::cfg.system.max_cpu_us / conf::cfg.system.max_instance_count;
        instance_resources.mem_kbytes = conf::cfg.system.max_mem_kbytes / conf::cfg.system.max_instance_count;
        instance_resources.swap_kbytes = instance_resources.mem_kbytes + (conf::cfg.system.max_swap_kbytes / conf::cfg.system.max_instance_count);
        instance_resources.storage_kbytes = conf::cfg.system.max_storage_kbytes / conf::cfg.system.max_instance_count;
        // Set run as group id 0 (sashimono user group id, root user inside docker container).
        // Because contract user is in sashimono user's group, so the contract user will get the group permissions.
        contract_ugid = {CONTRACT_USER_ID, CONTRACT_GROUP_ID};

        return 0;
    }

    /**
     * Do hp related cleanups.
     */
    void deinit()
    {
        is_shutting_down = true;

        if (db != NULL)
            sqlite::close_db(&db);
    }

    /**
     * Create a new instance of hotpocket. A new contract is created with docker image.
     * @param error_msg Error message if any.
     * @param info Structure holding the generated instance info.
     * @param owner_pubkey Public key of the instance owner.
     * @param contract_id Contract id to be configured.
     * @param image Docker image name to use (image prefix name must exists).
     * @return 0 on success and -1 on error.
     */
    int create_new_instance(std::string &error_msg, instance_info &info, std::string_view container_name, std::string_view owner_pubkey, const std::string &contract_id, const std::string &image, std::string_view outbound_ipv6, std::string_view outbound_net_interface)
    {
        // Creating an instance with same name is not allowed.
        hp::instance_info existing_instance;
        if (sqlite::get_instance(db, container_name, existing_instance) == 0)
        {
            error_msg = INSTANCE_ALREADY_EXISTS;
            LOG_ERROR << "Found another instance with name: " << container_name << ".";
            return -1;
        }

        // If the max allowed instance count is already allocated. We won't allow more.
        const int allocated_count = sqlite::get_allocated_instance_count(db);
        if (allocated_count == -1)
        {
            error_msg = DB_READ_ERROR;
            LOG_ERROR << "Error getting allocated instance count from db.";
            return -1;
        }
        else if ((size_t)allocated_count >= conf::cfg.system.max_instance_count)
        {
            error_msg = MAX_ALLOCATION_REACHED;
            LOG_ERROR << "Max instance count is reached.";
            return -1;
        }

        LOG_INFO << "Resources for instance - CPU: " << instance_resources.cpu_us << " MicroS, RAM: " << instance_resources.mem_kbytes << " KB, Storage: " << instance_resources.storage_kbytes << " KB.";

        // First check whether contract_id is valid uuid.
        if (!crypto::verify_uuid(contract_id))
        {
            error_msg = CONTRACT_ID_INVALID;
            LOG_ERROR << "Provided contract id is not a valid uuid.";
            return -1;
        }

        // Allow any image outside of Evernode labs
        // if (image.substr(0, conf::cfg.docker.image_prefix.size()) != conf::cfg.docker.image_prefix)
        // {
        //     error_msg = DOCKER_IMAGE_INVALID;
        //     LOG_ERROR << "Provided docker image is not allowed.";
        //     return -1;
        // }

        // user-install.sh needs the full image name to read the tenant's settings. Docker needs it without them.
        std::string docker_image;
        if (strip_image_settings(image, docker_image) == -1)
        {
            error_msg = DOCKER_IMAGE_INVALID;
            LOG_ERROR << "Provided docker image is not valid: " << image;
            return -1;
        }

        ports instance_ports;
        if (!vacant_ports.empty())
        {
            // Assign a port pair from one of destroyed instances.
            instance_ports = vacant_ports.back();
            last_port_assign_from_vacant = true;
        }
        else
        {
            if (last_port_assign_from_vacant)
            {
                sqlite::get_max_ports(db, last_assigned_ports);
                last_port_assign_from_vacant = false;
            }
            instance_ports = {(uint16_t)(last_assigned_ports.peer_port + 1), (uint16_t)(last_assigned_ports.user_port + 1), (uint16_t)(last_assigned_ports.gp_tcp_port_start + 2), (uint16_t)(last_assigned_ports.gp_udp_port_start + 2)};
        }

        int user_id;
        std::string username;
        std::string install_error;
        if (install_user(
                install_error, user_id, username, instance_resources.cpu_us, instance_resources.mem_kbytes, instance_resources.swap_kbytes,
                instance_resources.storage_kbytes, container_name, instance_ports, image, outbound_ipv6, outbound_net_interface, owner_pubkey) == -1)
        {
            error_msg = install_error.empty() ? USER_INSTALL_ERROR : install_error;
            return -1;
        }

        const std::string contract_dir = util::get_user_contract_dir(username, container_name);

        if (create_contract(username, owner_pubkey, contract_id, contract_dir, instance_ports, info) == -1 ||
            create_container(username, docker_image, image, container_name, contract_dir, instance_ports, info) == -1 ||
            start_instance_setup(username) == -1)
        {
            error_msg = INSTANCE_ERROR;
            LOG_ERROR << "Error creating hp instance for " << owner_pubkey;
            // Remove user if instance creation failed.
            uninstall_user(username, instance_ports, container_name);
            return -1;
        }

        if (sqlite::insert_hp_instance_row(db, info) == -1)
        {
            error_msg = DB_WRITE_ERROR;
            LOG_ERROR << "Error inserting instance data into db for " << owner_pubkey;
            // Remove container and uninstall user if database update failed.
            docker_remove(username, container_name);
            uninstall_user(username, instance_ports, container_name);
            return -1;
        }

        if (last_port_assign_from_vacant)
            vacant_ports.pop_back();
        else
            last_assigned_ports = instance_ports;

        return 0;
    }

    /**
     * Removes the tenant's custom settings from a docker image name.
     * Tenants can add settings to the image tag or tagless image name, each starting with "--", for example
     * "evernode/sashimono:hp.latest--peer--1234--env--KEY-value" or "nginx--gptcp1--80".
     * user-install.sh reads them from the full name and records the unified parsed fields in container.cfg,
     * while docker receives the clean image reference without custom settings.
     * @param image Docker image name as given by the tenant.
     * @param docker_image Image name without the settings.
     * @return 0 on success. -1 if the result is not a usable image name.
     */
    int strip_image_settings(std::string_view image, std::string &docker_image)
    {
        // The tag starts after the last ':', but only if that ':' comes after the last '/'.
        // A ':' before the last '/' is a registry port, for example "host:5000/image".
        const size_t last_slash = image.rfind('/');
        const size_t tag_colon = image.rfind(':');
        const bool has_tag = tag_colon != std::string_view::npos && (last_slash == std::string_view::npos || tag_colon > last_slash);

        docker_image = image;
        if (has_tag)
        {
            const std::string_view tag = image.substr(tag_colon + 1);
            const size_t settings_pos = tag.find("--");
            if (settings_pos != std::string_view::npos)
            {
                // A tag that only holds settings ("image:--peer--1234") means "latest". user-install.sh pulls the same.
                const std::string_view version = tag.substr(0, settings_pos);
                docker_image = std::string(image.substr(0, tag_colon + 1));
                docker_image.append(version.empty() ? std::string_view("latest") : version);
            }
        }
        else
        {
            // Tagless image with settings, e.g. "nginx--gptcp1--80" or "ghcr.io/org/app--gptcp1--8080".
            const size_t name_start = (last_slash == std::string_view::npos) ? 0 : last_slash + 1;
            const size_t settings_pos = image.find("--", name_start);
            if (settings_pos != std::string_view::npos)
            {
                docker_image = std::string(image.substr(0, settings_pos));
            }
        }

        if (!util::is_valid_docker_image_ref(docker_image))
            return -1;

        return 0;
    }

    /**
     * Initiate the instance. The config will be updated and container will be started.
     * @param error_msg Error message if any.
     * @param container_name Name of the container.
     * @param config_msg Config values for the hp instance.
     * @return 0 on success and -1 on error.
     */
    int initiate_instance(std::string &error_msg, std::string_view container_name, const msg::initiate_msg &config_msg)
    {
        instance_info info;
        const int res = sqlite::is_container_exists(db, container_name, info);
        if (res == 0)
        {
            error_msg = NO_CONTAINER;
            LOG_ERROR << "Given container not found. name: " << container_name;
            return -1;
        }
        else if (info.status != CONTAINER_STATES[STATES::CREATED])
        {
            error_msg = DUP_CONTAINER;
            LOG_ERROR << "Given container is already initiated. name: " << container_name;
            return -1;
        }

        // Read the config file into json document object.
        const std::string contract_dir = util::get_user_contract_dir(info.username, container_name);
        std::string config_file_path(contract_dir);
        config_file_path.append("/cfg/hp.cfg");
        const int config_fd = open(config_file_path.data(), O_RDWR, FILE_PERMS);
        if (config_fd == -1)
        {
            error_msg = CONF_READ_ERROR;
            LOG_ERROR << errno << ": Error opening config file " << config_file_path;
            return -1;
        }

        jsoncons::ojson d;
        std::string hpfs_log_level;
        bool is_full_history;
        if (util::read_json_file(config_fd, d) == -1 ||
            write_json_values(d, config_msg.config) == -1 ||
            read_json_values(d, hpfs_log_level, is_full_history) == -1 ||
            util::write_json_file(config_fd, d) == -1 ||
            hpfs::update_service_conf(info.username, hpfs_log_level, is_full_history) == -1 ||
            hpfs::start_hpfs_systemd(info.username) == -1)
        {
            error_msg = CONTAINER_CONF_ERROR;
            LOG_ERROR << "Error when setting up container. name: " << container_name;
            close(config_fd);
            return -1;
        }
        close(config_fd);

        if (docker_start(info.username, container_name) == -1)
        {
            error_msg = CONTAINER_START_ERROR;
            LOG_ERROR << "Error when starting container. name: " << container_name;
            // Stop started hpfs processes if starting instance failed.
            hpfs::stop_hpfs_systemd(info.username);
            return -1;
        }

        if (sqlite::update_status_in_container(db, container_name, CONTAINER_STATES[STATES::RUNNING]) == -1)
        {
            error_msg = CONTAINER_UPDATE_ERROR;
            LOG_ERROR << "Error when updating container status. name: " << container_name;
            // Stop started docker and hpfs processes if database update fails.
            docker_stop(info.username, container_name);
            hpfs::stop_hpfs_systemd(info.username);
            return -1;
        }

        return 0;
    }

    /**
     * Maps user-install.sh INST_ERR reason codes to clear, JSON-safe tenant error strings.
     */
    static std::string map_install_error_code(std::string_view raw_code)
    {
        if (raw_code == "DOCKER_PULL" || raw_code == "DOCKER_MANIFEST" || raw_code == "DOCKER_LOAD" ||
            raw_code == "DOCKER_TAG" || raw_code == "DOCKER_TAG2" || raw_code == "DOCKER_STRIP_DEV" || raw_code == "DOCKER_LAYER_FILTER")
            return "unable_to_pull_image";
        if (raw_code == "DOCKER_SIZE")
            return "image_exceeds_disk_quota";
        if (raw_code == "IMAGE_AUTH_NEEDED")
            return "image_auth_required";
        if (raw_code == "IMAGE_IS_BLOCKLISTED")
            return "image_blocklisted";
        if (raw_code == "IMAGE_PULL_BLOCKED")
            return "image_pull_blocked";
        if (raw_code == "INVALID_ENV_SETTING")
            return "invalid_env_setting";
        if (raw_code == "INVALID_IMAGE_SETTINGS" || raw_code == "BAD_IMAGE")
            return "invalid_image_settings";
        if (raw_code == "REP_SLOT_RESERVED")
            return "reputation_slot_reserved";
        if (raw_code == "NO_AUTHZ_PLUGIN")
            return "missing_authz_plugin";
        if (raw_code == "NO_SECURITY_API")
            return "no_security_api";
        if (raw_code == "NO_ACME")
            return "custom_domain_unsupported";
        if (raw_code == "QUOTA_OFF")
            return "host_quota_error";
        if (raw_code == "SWARM_INIT_ERR")
            return "swarm_init_error";

        // Preserve short safe diagnostic codes (lowercased) while avoiding arbitrary/invalid JSON chars.
        std::string safe;
        for (const char c : raw_code)
        {
            if (safe.size() >= 40)
                break;
            if (c >= 'A' && c <= 'Z')
                safe.push_back(static_cast<char>(c - 'A' + 'a'));
            else if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-')
                safe.push_back(c);
            else
                return USER_INSTALL_ERROR;
        }
        return safe.empty() ? std::string(USER_INSTALL_ERROR) : (std::string(USER_INSTALL_ERROR) + ":" + safe);
    }

    /**
     * Swarm service names follow RFC 1123 DNS label limits (max 63 chars), whereas Evernode URIToken IDs are 64 hex chars.
     */
    static std::string swarm_service_name(std::string_view container_name)
    {
        return std::string(container_name.size() > 63 ? container_name.substr(0, 63) : container_name);
    }

    /**
     * Builds a rootless docker CLI command for the given sashi user with optional extra env vars and timeout.
     */
    static std::string build_docker_cmd(std::string_view username, std::string_view subcmd, std::string_view extra_env = "", uint32_t timeout_secs = 0)
    {
        std::string cmd;
        cmd.reserve(128 + extra_env.size() + username.size() + conf::ctx.exe_dir.size() + subcmd.size());
        if (!extra_env.empty())
        {
            cmd += extra_env;
            cmd += ' ';
        }
        cmd += "DOCKER_HOST=unix:///run/user/$(id -u ";
        cmd += username;
        cmd += ")/docker.sock ";
        if (timeout_secs > 0)
        {
            cmd += "timeout --foreground -v -s SIGINT ";
            cmd += std::to_string(timeout_secs);
            cmd += "s ";
        }
        cmd += conf::ctx.exe_dir;
        cmd += "/dockerbin/docker ";
        cmd += subcmd;
        return cmd;
    }

    /**
     * Resolves the first Swarm service ID on an isolated user's rootless Docker daemon (for pre-upgrade
     * Swarm instances whose service name may differ from container_name or that predate container.cfg).
     */
    static std::string resolve_live_swarm_service(std::string_view username)
    {
        if (!util::is_valid_sashi_username(username))
            return "";
        const std::string cmd = build_docker_cmd(username, "service ls -q 2>/dev/null");
        FILE *fp = popen(cmd.c_str(), "r");
        if (!fp)
            return "";
        char buf[128] = {0};
        std::string sid;
        if (fgets(buf, sizeof(buf), fp) != nullptr)
        {
            sid = buf;
            while (!sid.empty() && (sid.back() == '\n' || sid.back() == '\r' || sid.back() == ' '))
                sid.pop_back();
        }
        pclose(fp);
        if (sid.size() < 12 || sid.size() > 64)
            return "";
        for (const char c : sid)
        {
            if (!std::isalnum(static_cast<unsigned char>(c)))
                return "";
        }
        return sid;
    }

    /**
     * Returns true if the instance's root-owned container.cfg specifies "mode": "swarm".
     * Falls back to checking live Swarm services on legacy pre-upgrade instances that lack container.cfg.
     */
    static bool is_swarm_instance(std::string_view username, std::string *resolved_svc_out = nullptr)
    {
        if (!util::is_valid_sashi_username(username))
            return false;
        const std::string settings_path = std::string(USERS_META_DIR) + std::string(username) + CONTAINER_SETTINGS_FILE;
        const int fd = open(settings_path.data(), O_RDONLY);
        if (fd != -1)
        {
            jsoncons::ojson d;
            const int res = util::read_json_file(fd, d);
            close(fd);
            if (res != -1)
            {
                try
                {
                    if (d.contains("mode") && d["mode"].is<std::string>())
                        return d["mode"].as<std::string>() == "swarm";
                }
                catch (const std::exception &)
                {
                }
            }
        }
        // Pre-upgrade legacy instance without container.cfg: check if a live Swarm service is running.
        const std::string live_svc = resolve_live_swarm_service(username);
        if (!live_svc.empty())
        {
            if (resolved_svc_out)
                *resolved_svc_out = live_svc;
            return true;
        }
        return false;
    }

    /**
     * Reads and validates an optional string array field from container.cfg, logging on every error path.
     */
    static int read_string_array(const jsoncons::ojson &d, const char *field, std::vector<std::string> &out,
                                 const std::function<bool(std::string_view)> &validator, std::string_view settings_file_path)
    {
        if (!d.contains(field) || d[field].is_null())
            return 0;
        if (!d[field].is_array())
        {
            LOG_ERROR << "Invalid " << field << " array in container settings file " << settings_file_path;
            return -1;
        }
        for (const auto &item : d[field].array_range())
        {
            if (!item.is<std::string>())
            {
                LOG_ERROR << "Non-string " << field << " entry in container settings file " << settings_file_path;
                return -1;
            }
            const std::string val = item.as<std::string>();
            if (validator && !validator(val))
            {
                LOG_ERROR << "Invalid " << field << " entry in " << settings_file_path;
                return -1;
            }
            out.push_back(val);
        }
        return 0;
    }

    /**
     * Creates a Docker container or Swarm service directly from root-owned container.cfg (1st-boot creation).
     * @param username Username of the instance user.
     * @param docker_image Clean container image name (settings stripped) to use if container.cfg does not override it.
     * @param full_image_name Full tenant-provided image name (with custom settings) to record in sa.sqlite / sashi list.
     * @param container_name Name of the container (64-char URIToken ID).
     * @param contract_dir Directory for the contract.
     * @param assigned_ports Assigned ports to the container.
     * @return 0 on success execution or -1 on error.
     */
    int create_container(std::string_view username, std::string_view docker_image, std::string_view full_image_name, std::string_view container_name, std::string_view contract_dir, const ports &assigned_ports, instance_info &info)
    {
        if (!util::is_valid_sashi_username(username))
        {
            LOG_ERROR << "Invalid instance username: " << username;
            return -1;
        }

        container_settings settings;
        if (read_container_settings(username, settings) == -1)
            return -1;

        const std::string_view effective_image = settings.image.empty() ? docker_image : std::string_view(settings.image);
        if (!util::is_valid_docker_image_ref(effective_image))
        {
            LOG_ERROR << "Invalid effective docker image: " << effective_image;
            return -1;
        }

        const bool is_swarm = (settings.mode == "swarm");
        const std::string meta_dir = std::string(USERS_META_DIR) + std::string(username);
        const std::string env_vars_file = meta_dir + ENV_VARS_FILE;
        const std::string docker_cfg_dir = meta_dir + "/docker";
        const uint32_t create_timeout_secs = conf::cfg.timeouts.docker_create_secs > 0
                                                 ? conf::cfg.timeouts.docker_create_secs
                                                 : conf::DEFAULT_DOCKER_CREATE_TIMEOUT_SECS;

        const std::vector<std::tuple<uint16_t, uint16_t, const char *>> port_mappings = {
            {assigned_ports.user_port, settings.user_port, "tcp"},
            {assigned_ports.peer_port, settings.peer_port, "tcp"},
            {assigned_ports.peer_port, settings.peer_port, "udp"},
            {assigned_ports.gp_tcp_port_start, settings.gp_tcp_port_1, "tcp"},
            {static_cast<uint16_t>(assigned_ports.gp_tcp_port_start + 1), settings.gp_tcp_port_2, "tcp"},
            {assigned_ports.gp_udp_port_start, settings.gp_udp_port_1, "udp"},
            {static_cast<uint16_t>(assigned_ports.gp_udp_port_start + 1), settings.gp_udp_port_2, "udp"}};

        std::string subcmd;
        subcmd.reserve(1024 + effective_image.length() + contract_dir.length() + env_vars_file.length());

        if (is_swarm)
        {
            const std::string svc_name = swarm_service_name(container_name);
            subcmd += "service create --detach=true --no-resolve-image --replicas 0 --stop-signal=SIGINT --log-driver local";
            subcmd += " --log-opt max-size=5m --log-opt max-file=2 --with-registry-auth --restart-condition any --name=";
            subcmd += util::shell_quote(svc_name);
            for (const auto &[pub, tgt, proto] : port_mappings)
                subcmd += " --publish mode=host,target=" + std::to_string(tgt) + ",published=" + std::to_string(pub) + ",protocol=" + proto;
            for (const auto &host : settings.extra_hosts)
                subcmd += " --host " + util::shell_quote(host);
            for (const auto &sec : settings.secrets)
                subcmd += " --secret " + util::shell_quote(sec);
            LOG_INFO << "Creating the docker swarm service. name: " << svc_name << ", image: " << effective_image;
        }
        else
        {
            subcmd += "create -t -i --stop-signal=SIGINT --log-driver local";
            subcmd += " --log-opt max-size=5m --log-opt max-file=2 --name=";
            subcmd += util::shell_quote(container_name);
            for (const auto &[pub, tgt, proto] : port_mappings)
            {
                subcmd += " -p " + std::to_string(pub) + ":" + std::to_string(tgt);
                if (std::string_view(proto) == "udp")
                    subcmd += "/udp";
            }
            subcmd += " --restart unless-stopped";
            for (const auto &host : settings.extra_hosts)
                subcmd += " --add-host=" + util::shell_quote(host);
            for (const auto &dev : settings.devices)
                subcmd += " --device=" + util::shell_quote(dev);
            LOG_INFO << "Creating the docker container. name: " << container_name << ", image: " << effective_image;
        }

        // Shared flags identical across Swarm service and standalone container creation.
        for (const auto &cap : settings.cap_add)
            subcmd += " --cap-add=" + cap;
        if (settings.read_only)
            subcmd += " --read-only";
        subcmd += " --mount " + util::shell_quote("type=bind,source=" + std::string(contract_dir) + ",target=/contract");
        for (const auto &vol : settings.volumes)
        {
            std::string vsrc, vdst;
            if (util::is_valid_volume_spec(vol, vsrc, vdst))
                subcmd += " --mount " + util::shell_quote("type=volume,source=" + vsrc + ",target=" + vdst);
        }
        subcmd += " --env-file " + util::shell_quote(env_vars_file);
        if (!settings.entrypoint.empty())
            subcmd += " --entrypoint " + util::shell_quote(settings.entrypoint);
        subcmd += " " + std::string(effective_image);
        if (!settings.command.empty())
        {
            for (const auto &arg : settings.command)
                subcmd += " " + util::shell_quote(arg);
        }
        else if (settings.run_contract)
        {
            subcmd += DOCKER_RUN_CONTRACT;
        }

        const std::string extra_env = is_swarm ? ("DOCKER_CONFIG=" + util::shell_quote(docker_cfg_dir)) : "";
        const std::string command = build_docker_cmd(username, subcmd, extra_env, create_timeout_secs);
        if (system(command.c_str()) != 0)
        {
            LOG_ERROR << "Error when creating instance (" << settings.mode << "). name: " << container_name;
            return -1;
        }

        info.container_name = container_name;
        info.contract_dir = contract_dir;
        // Preserve the full tenant-provided image name (with settings) in sa.sqlite / sashi list.
        info.image_name = full_image_name;
        return 0;
    }

    /**
     * Reads complete container/service settings written by user-install.sh
     * from the root-owned /etc/sashimono/users/<user>/container.cfg file.
     * @param username Username of the instance user.
     * @param settings Container settings to be populated.
     * @return 0 on success and -1 on error.
     */
    int read_container_settings(std::string_view username, container_settings &settings)
    {
        if (!util::is_valid_sashi_username(username))
        {
            LOG_ERROR << "Invalid instance username: " << username;
            return -1;
        }

        const std::string settings_file_path = std::string(USERS_META_DIR) + std::string(username) + CONTAINER_SETTINGS_FILE;
        const int settings_fd = open(settings_file_path.data(), O_RDONLY);
        if (settings_fd == -1)
        {
            LOG_ERROR << errno << ": Error opening container settings file " << settings_file_path;
            return -1;
        }

        jsoncons::ojson d;
        const int res = util::read_json_file(settings_fd, d);
        close(settings_fd);
        if (res == -1)
            return -1;

        try
        {
            if (d.contains("mode") && !d["mode"].is_null())
            {
                if (!d["mode"].is<std::string>())
                {
                    LOG_ERROR << "Invalid mode in container settings file " << settings_file_path;
                    return -1;
                }
                settings.mode = d["mode"].as<std::string>();
                if (settings.mode != "container" && settings.mode != "swarm")
                {
                    LOG_ERROR << "Unsupported mode '" << settings.mode << "' in " << settings_file_path;
                    return -1;
                }
            }

            const std::vector<std::pair<const char *, uint16_t *>> port_fields = {
                {"peer_port", &settings.peer_port},
                {"user_port", &settings.user_port},
                {"gp_tcp_port_1", &settings.gp_tcp_port_1},
                {"gp_tcp_port_2", &settings.gp_tcp_port_2},
                {"gp_udp_port_1", &settings.gp_udp_port_1},
                {"gp_udp_port_2", &settings.gp_udp_port_2}};
            for (const auto &[field, port] : port_fields)
            {
                if (!d[field].is<uint16_t>() || d[field].as<uint16_t>() == 0)
                {
                    LOG_ERROR << "Invalid " << field << " in container settings file " << settings_file_path;
                    return -1;
                }
                *port = d[field].as<uint16_t>();
            }

            if (!d["run_contract"].is<bool>())
            {
                LOG_ERROR << "Invalid run_contract in container settings file " << settings_file_path;
                return -1;
            }
            settings.run_contract = d["run_contract"].as<bool>();

            if (d.contains("read_only") && !d["read_only"].is_null())
            {
                if (!d["read_only"].is<bool>())
                {
                    LOG_ERROR << "Invalid read_only in container settings file " << settings_file_path;
                    return -1;
                }
                settings.read_only = d["read_only"].as<bool>();
            }

            // Optional image fields written by user-install.sh (effective boot image, stripped source image, version, switches).
            for (const auto &[field, target, validate_ref] : std::vector<std::tuple<const char *, std::string *, bool>>{
                     {"image", &settings.image, true},
                     {"source_image", &settings.source_image, true},
                     {"image_version", &settings.image_version, false},
                     {"image_switches", &settings.image_switches, false},
                     {"entrypoint", &settings.entrypoint, false}})
            {
                if (d.contains(field) && !d[field].is_null())
                {
                    if (!d[field].is<std::string>())
                    {
                        LOG_ERROR << "Invalid " << field << " in container settings file " << settings_file_path;
                        return -1;
                    }
                    *target = d[field].as<std::string>();
                    if (validate_ref && !target->empty() && !util::is_valid_docker_image_ref(*target))
                    {
                        LOG_ERROR << "Unsafe " << field << " reference in container settings file " << settings_file_path;
                        return -1;
                    }
                }
            }

            auto volume_validator = [](std::string_view spec) {
                std::string vsrc, vdst;
                return util::is_valid_volume_spec(spec, vsrc, vdst);
            };
            if (read_string_array(d, "command", settings.command, nullptr, settings_file_path) == -1 ||
                read_string_array(d, "cap_add", settings.cap_add, util::is_valid_cap_name, settings_file_path) == -1 ||
                read_string_array(d, "extra_hosts", settings.extra_hosts, util::is_valid_host_mapping, settings_file_path) == -1 ||
                read_string_array(d, "devices", settings.devices, util::is_valid_device_path, settings_file_path) == -1 ||
                read_string_array(d, "secrets", settings.secrets, util::is_valid_secret_name, settings_file_path) == -1 ||
                read_string_array(d, "volumes", settings.volumes, volume_validator, settings_file_path) == -1)
            {
                return -1;
            }
        }
        catch (const std::exception &e)
        {
            LOG_ERROR << "Invalid container settings file " << settings_file_path << ". " << e.what();
            return -1;
        }

        return 0;
    }

    /**
     * Starts the root-owned instance setup service (sashi-setup-<user>.service),
     * which writes the contract's env.vars/instance_publickey, transitions to Swarm if enabled,
     * and sets up the instance's custom domain/SSL.
     * It is not waited for, because the domain setup can take minutes.
     * @param username Username of the instance user.
     * @return 0 on success and -1 on error.
     */
    int start_instance_setup(std::string_view username)
    {
        if (!util::is_valid_sashi_username(username))
        {
            LOG_ERROR << "Invalid instance username for setup service: " << username;
            return -1;
        }
        const std::string command = "systemctl start --no-block sashi-setup-" + std::string(username) + ".service";
        if (system(command.c_str()) != 0)
        {
            LOG_ERROR << "Error starting the instance setup service of user " << username;
            return -1;
        }
        return 0;
    }

    /**
     * Stops the container with given name if exists.
     * @param container_name Name of the container.
     * @return 0 on success execution or relavent error code on error.
     */
    int stop_container(std::string_view container_name)
    {
        instance_info info;
        const int res = sqlite::is_container_exists(db, container_name, info);
        if (res == 0)
        {
            LOG_ERROR << "Given container not found. name: " << container_name;
            return -1;
        }
        else if (info.status != CONTAINER_STATES[STATES::RUNNING])
        {
            LOG_ERROR << "Given container is not running. name: " << container_name;
            return -1;
        }

        if (docker_stop(info.username, container_name) == -1 ||
            sqlite::update_status_in_container(db, container_name, CONTAINER_STATES[STATES::STOPPED]) == -1 ||
            hpfs::stop_hpfs_systemd(info.username) == -1)
        {
            LOG_ERROR << "Error when stopping container. name: " << container_name;
            return -1;
        }

        return 0;
    }

    /**
     * Starts the container with given name if exists.
     * @param container_name Name of the container.
     * @return 0 on success execution or relavent error code on error.
     */
    int start_container(std::string_view container_name)
    {
        instance_info info;
        const int res = sqlite::is_container_exists(db, container_name, info);
        if (res == 0)
        {
            LOG_ERROR << "Given container not found. name: " << container_name;
            return -1;
        }
        else if (info.status != CONTAINER_STATES[STATES::STOPPED])
        {
            LOG_ERROR << "Given container is not stopped. name: " << container_name;
            return -1;
        }
        // Read the config file into json document object.
        const std::string contract_dir = util::get_user_contract_dir(info.username, container_name);
        std::string config_file_path(contract_dir);
        config_file_path.append("/cfg/hp.cfg");
        const int config_fd = open(config_file_path.data(), O_RDONLY, FILE_PERMS);
        if (config_fd == -1)
        {
            LOG_ERROR << errno << ": Error opening hp config file " << config_file_path;
            return -1;
        }

        jsoncons::ojson d;
        std::string hpfs_log_level;
        bool is_full_history;
        if (util::read_json_file(config_fd, d) == -1 ||
            read_json_values(d, hpfs_log_level, is_full_history) == -1 ||
            hpfs::update_service_conf(info.username, hpfs_log_level, is_full_history) == -1 ||
            hpfs::start_hpfs_systemd(info.username) == -1 ||
            docker_start(info.username, container_name) == -1)
        {
            LOG_ERROR << "Error when starting container. name: " << container_name;
            close(config_fd);
            return -1;
        }
        close(config_fd);

        if (sqlite::update_status_in_container(db, container_name, CONTAINER_STATES[STATES::RUNNING]) == -1)
        {
            LOG_ERROR << "Error when starting container. name: " << container_name;
            // Stop started docker and hpfs processes if database update fails.
            docker_stop(info.username, container_name);
            hpfs::stop_hpfs_systemd(info.username);
            return -1;
        }

        return 0;
    }

    /**
     * Execute docker start <container_name> (or docker service scale <svc>=1 for Swarm instances).
     * @param username Username of the instance user.
     * @param container_name Name of the container.
     * @return 0 on successful execution and -1 on error.
     */
    int docker_start(std::string_view username, std::string_view container_name)
    {
        if (!util::is_valid_sashi_username(username))
            return -1;
        std::string live_svc;
        const bool swarm = is_swarm_instance(username, &live_svc);
        const std::string svc_target = !live_svc.empty() ? live_svc : swarm_service_name(container_name);
        const std::string subcmd = swarm
                                       ? ("service scale --detach=true " + util::shell_quote(svc_target + "=1"))
                                       : ("start " + util::shell_quote(container_name));
        return system(build_docker_cmd(username, subcmd).c_str()) == 0 ? 0 : -1;
    }

    /**
     * Execute docker stop <container_name> (or docker service scale <svc>=0 for Swarm instances).
     * @param username Username of the instance user.
     * @param container_name Name of the container.
     * @return 0 on successful execution and -1 on error.
     */
    int docker_stop(std::string_view username, std::string_view container_name)
    {
        if (!util::is_valid_sashi_username(username))
            return -1;
        std::string live_svc;
        const bool swarm = is_swarm_instance(username, &live_svc);
        const std::string svc_target = !live_svc.empty() ? live_svc : swarm_service_name(container_name);
        const std::string subcmd = swarm
                                       ? ("service scale --detach=true " + util::shell_quote(svc_target + "=0"))
                                       : ("stop " + util::shell_quote(container_name));
        return system(build_docker_cmd(username, subcmd).c_str()) == 0 ? 0 : -1;
    }

    /**
     * Execute docker rm <container_name> (or docker service rm <svc> for Swarm instances).
     * @param username Username of the instance user.
     * @param container_name Name of the container.
     * @return 0 on successful execution and -1 on error.
     */
    int docker_remove(std::string_view username, std::string_view container_name)
    {
        if (!util::is_valid_sashi_username(username))
            return -1;
        std::string live_svc;
        const bool swarm = is_swarm_instance(username, &live_svc);
        const std::string svc_target = !live_svc.empty() ? live_svc : swarm_service_name(container_name);
        const std::string subcmd = swarm
                                       ? ("service rm " + util::shell_quote(svc_target))
                                       : ("rm -f " + util::shell_quote(container_name));
        return system(build_docker_cmd(username, subcmd).c_str()) == 0 ? 0 : -1;
    }

    /**
     * Destroy the container with given name if exists.
     * @param error_msg Error message if any.
     * @param container_name Name of the container.
     * @return 0 on success execution or relavent error code on error.
     */
    int destroy_container(std::string &error_msg, std::string_view container_name)
    {
        instance_info info;
        const int res = sqlite::is_container_exists(db, container_name, info);
        if (res == 0)
        {
            error_msg = NO_CONTAINER;
            LOG_ERROR << "Given container not found. name: " << container_name;
            return -1;
        }

        LOG_INFO << "Deleting instance " << container_name;
        if (uninstall_user(info.username, info.assigned_ports, container_name) == -1 ||
            // sqlite::update_status_in_container(db, container_name, CONTAINER_STATES[STATES::DESTROYED]) == -1) // Soft Deletion.
            sqlite::delete_hp_instance(db, container_name) == -1) // Permanent Deletion.
        {
            error_msg = USER_UNINSTALL_ERROR;
            return -1;
        }
        // Add the port pair of the destroyed container to the vacant port vector.
        if (std::find(vacant_ports.begin(), vacant_ports.end(), info.assigned_ports) == vacant_ports.end())
        {
            if (info.assigned_ports.gp_tcp_port_start == 0)
            {
                const uint16_t increment = ((info.assigned_ports.peer_port - conf::cfg.hp.init_peer_port) * 2);
                const uint16_t gp_tcp_port_start = conf::cfg.hp.init_gp_tcp_port + increment;
                const uint16_t gp_udp_port_start = conf::cfg.hp.init_gp_udp_port + increment;
                vacant_ports.push_back({info.assigned_ports.user_port, info.assigned_ports.peer_port, gp_tcp_port_start, gp_udp_port_start});
            }
            else
            {
                vacant_ports.push_back(info.assigned_ports);
            }
        }

        return 0;
    }

    /**
     * Creates a copy of default contract with the given name and the ports in the instance folder given in the config file.
     * @param username Name of the instance user.
     * @param owner_pubkey Public key of the owner of the instance.
     * @param contract_id Contract id to be configured.
     * @param contract_dir Directory of the contract.
     * @param assigned_ports Assigned ports to the instance.
     * @param info Information of the created contract instance.
     * @return -1 on error and 0 on success.
     *
     */
    int create_contract(std::string_view username, std::string_view owner_pubkey, std::string_view contract_id,
                        std::string_view contract_dir, const ports &assigned_ports, instance_info &info)
    {
        // Creating a temporary directory to do the config manipulations before moved to the contract dir.
        // Folders inside /tmp directory will be cleaned after a reboot. So this will self cleanup folders
        // that might be remaining due to another error in the workflow.
        char templ[17] = "/tmp/sashiXXXXXX";
        const char *temp_dirpath = mkdtemp(templ);
        if (temp_dirpath == NULL)
        {
            LOG_ERROR << errno << ": Error creating temporary directory to create contract folder.";
            return -1;
        }
        const std::string cp_command = "cp -r " + util::shell_quote(conf::ctx.contract_template_path) + "/. " + util::shell_quote(temp_dirpath);
        if (system(cp_command.c_str()) != 0)
        {
            LOG_ERROR << errno << ": Default contract copying failed to " << temp_dirpath;
            return -1;
        }

        const std::string config_dir = std::string(temp_dirpath) + "/cfg";

        // Read the config file into json document object.
        const std::string config_file_path = config_dir + "/hp.cfg";
        const int config_fd = open(config_file_path.data(), O_RDWR, FILE_PERMS);

        if (config_fd == -1)
        {
            LOG_ERROR << errno << ": Error opening hp config file " << config_file_path;
            return -1;
        }

        jsoncons::ojson d;
        if (util::read_json_file(config_fd, d) == -1)
        {
            close(config_fd);
            return -1;
        }

        std::string pubkey, seckey;
        crypto::generate_signing_keys(pubkey, seckey);

        const std::string pubkey_hex = util::to_hex(pubkey);

        d["node"]["public_key"] = pubkey_hex;
        d["node"]["private_key"] = util::to_hex(seckey);
        d["contract"]["id"] = contract_id;
        d["contract"]["run_as"] = contract_ugid.to_string();
        jsoncons::ojson unl(jsoncons::json_array_arg);
        unl.push_back(util::to_hex(pubkey));
        d["contract"]["unl"] = unl;
        d["contract"]["bin_path"] = "bootstrap_contract";
        d["contract"]["bin_args"] = owner_pubkey;
        d["mesh"]["port"] = assigned_ports.peer_port;
        d["user"]["port"] = assigned_ports.user_port;
        d["hpfs"]["external"] = true;

        if (util::write_json_file(config_fd, d) == -1)
        {
            LOG_ERROR << "Writing modified hp config failed.";
            close(config_fd);
            return -1;
        }
        close(config_fd);

        // Move the contract to contract dir
        const std::string mv_command = "mv " + util::shell_quote(temp_dirpath) + " " + util::shell_quote(contract_dir);
        if (system(mv_command.c_str()) != 0)
        {
            LOG_ERROR << "Default contract moving failed to " << contract_dir;
            return -1;
        }

        // Transfer ownership to the instance user and give group write access for contract user.
        const std::string own_command = "chown -R " + util::shell_quote(std::string(username) + ":" + std::string(username)) + " " + util::shell_quote(contract_dir);
        const std::string perm_command = "chmod -R 0775 " + util::shell_quote(contract_dir);
        if (system(own_command.c_str()) != 0 || system(perm_command.c_str()) != 0)
        {
            LOG_ERROR << "Changing contract ownership and permissions failed " << contract_dir;
            return -1;
        }

        info.owner_pubkey = owner_pubkey;
        info.username = username;
        info.contract_dir = contract_dir;
        info.ip = conf::cfg.hp.host_address;
        info.contract_id = contract_id;
        info.pubkey = pubkey_hex;
        info.assigned_ports = assigned_ports;
        info.status = CONTAINER_STATES[STATES::CREATED];
        return 0;
    }

    /**
     * Check the status of the given container (or Swarm service) using docker inspect / service ps.
     * @param username Username of the instance user.
     * @param container_name Name of the container.
     * @param status The variable that holds the status of the container.
     * @return 0 on success and -1 on error.
     */
    int check_instance_status(std::string_view username, std::string_view container_name, std::string &status)
    {
        if (!util::is_valid_sashi_username(username))
            return -1;

        if (is_swarm_instance(username))
        {
            const std::string svc_name = swarm_service_name(container_name);
            const std::string command = build_docker_cmd(
                username,
                "service ps --filter desired-state=running --format '{{.CurrentState}}' " + util::shell_quote(svc_name) + " | head -n 1");
            char buffer[64] = {0};
            if (util::execute_bash_cmd(command.c_str(), buffer, sizeof(buffer)) == -1)
            {
                status = CONTAINER_STATES[STATES::STOPPED];
                return 0;
            }
            std::string state_str(buffer);
            if (state_str.rfind("Running", 0) == 0 || state_str.rfind("Starting", 0) == 0 || state_str.rfind("Preparing", 0) == 0)
                status = CONTAINER_STATES[STATES::RUNNING];
            else
                status = CONTAINER_STATES[STATES::EXITED];
            return 0;
        }

        const std::string command = build_docker_cmd(
            username,
            "inspect --format='{{json .State.Status}}' " + util::shell_quote(container_name));
        char buffer[20] = {0};
        if (util::execute_bash_cmd(command.c_str(), buffer, sizeof(buffer)) == -1)
            return -1;

        status = buffer;
        if (status.length() >= 3)
            status = status.substr(1, status.length() - 3);

        return 0;
    }

    /**
     * Read only required contract config values
     * @param d Json file to be read.
     * @param hpfs_log_level Hpfs log level.
     * @param is_full_history Contract history mode.
     * @return 0 on success. -1 on failure.
     */
    int read_json_values(const jsoncons::ojson &d, std::string &hpfs_log_level, bool &is_full_history)
    {
        try
        {
            hpfs_log_level = d["hpfs"]["log"]["log_level"].as<std::string>();
        }
        catch (const std::exception &e)
        {
            LOG_ERROR << "Invalid contract config hpfs log. " << e.what();
            return -1;
        }

        const std::unordered_set<std::string> valid_loglevels({"dbg", "inf", "wrn", "err"});
        if (valid_loglevels.count(hpfs_log_level) != 1)
        {
            LOG_ERROR << "Invalid hpfs loglevel configured. Valid values: dbg|inf|wrn|err";
            return -1;
        }

        try
        {
            if (d["node"]["history"] == "full")
                is_full_history = true;
            else if (d["node"]["history"] == "custom")
                is_full_history = false;
            else
            {
                LOG_ERROR << "Invalid history mode. 'full' or 'custom' expected.";
                return -1;
            }
        }
        catch (const std::exception &e)
        {
            LOG_ERROR << "Invalid contract config history mode. " << e.what();
            return -1;
        }

        return 0;
    }

    /**
     * Write contract config values (only updated if provided config values are not empty) into the json file.
     * @param d Json file to be populated.
     * @param config Config values to be updated.
     * @return 0 on success. -1 on failure.
     */
    int write_json_values(jsoncons::ojson &d, const msg::config_struct &config)
    {
        // Contract
        {
            if (!config.contract.unl.empty())
            {
                jsoncons::ojson unl(jsoncons::json_array_arg);
                for (auto &pubkey : config.contract.unl)
                    unl.push_back(util::to_hex(pubkey));
                d["contract"]["unl"] = unl;
            }

            if (config.contract.execute.has_value())
                d["contract"]["execute"] = config.contract.execute.value();

            if (!config.contract.environment.empty())
                d["contract"]["environment"] = config.contract.environment;

            if (config.contract.max_input_ledger_offset.has_value())
                d["contract"]["max_input_ledger_offset"] = config.contract.max_input_ledger_offset.value();

            if (config.contract.consensus.mode.has_value())
                d["contract"]["consensus"]["mode"] = config.contract.consensus.mode.value();

            if (config.contract.consensus.roundtime.has_value())
                d["contract"]["consensus"]["roundtime"] = config.contract.consensus.roundtime.value();

            if (config.contract.consensus.stage_slice.has_value())
                d["contract"]["consensus"]["stage_slice"] = config.contract.consensus.stage_slice.value();

            if (config.contract.consensus.threshold.has_value())
                d["contract"]["consensus"]["threshold"] = config.contract.consensus.threshold.value();

            if (config.contract.npl.mode.has_value())
                d["contract"]["npl"]["mode"] = config.contract.npl.mode.value();

            if (config.contract.round_limits.user_input_bytes.has_value())
                d["contract"]["round_limits"]["user_input_bytes"] = config.contract.round_limits.user_input_bytes.value();

            if (config.contract.round_limits.user_output_bytes.has_value())
                d["contract"]["round_limits"]["user_output_bytes"] = config.contract.round_limits.user_output_bytes.value();

            if (config.contract.round_limits.npl_output_bytes.has_value())
                d["contract"]["round_limits"]["npl_output_bytes"] = config.contract.round_limits.npl_output_bytes.value();

            if (config.contract.round_limits.proc_cpu_seconds.has_value())
                d["contract"]["round_limits"]["proc_cpu_seconds"] = config.contract.round_limits.proc_cpu_seconds.value();

            if (config.contract.round_limits.proc_mem_bytes.has_value())
                d["contract"]["round_limits"]["proc_mem_bytes"] = config.contract.round_limits.proc_mem_bytes.value();

            if (config.contract.round_limits.proc_ofd_count.has_value())
                d["contract"]["round_limits"]["proc_ofd_count"] = config.contract.round_limits.proc_ofd_count.value();

            if (config.contract.round_limits.exec_timeout.has_value())
                d["contract"]["round_limits"]["exec_timeout"] = config.contract.round_limits.exec_timeout.value();

            if (config.contract.log.max_mbytes_per_file.has_value())
                d["contract"]["log"]["max_mbytes_per_file"] = config.contract.log.max_mbytes_per_file.value();

            if (config.contract.log.max_file_count.has_value())
                d["contract"]["log"]["max_file_count"] = config.contract.log.max_file_count.value();
        }

        // Node
        {
            if (!config.node.role.empty())
            {
                if (config.node.role != "observer" && config.node.role != "validator")
                {
                    LOG_ERROR << "Invalid role value observer|validator";
                    return -1;
                }
                d["node"]["role"] = config.node.role;
            }

            if (!config.node.history.empty())
            {
                if (config.node.history != "full" && config.node.history != "custom")
                {
                    LOG_ERROR << "Invalid history value full|custom";
                    return -1;
                }
                d["node"]["history"] = config.node.history;
            }

            if (config.node.history_config.max_primary_shards.has_value())
                d["node"]["history_config"]["max_primary_shards"] = config.node.history_config.max_primary_shards.value();

            if (config.node.history_config.max_raw_shards.has_value())
                d["node"]["history_config"]["max_raw_shards"] = config.node.history_config.max_raw_shards.value();

            if (d["node"]["history"].as<std::string>() == "custom" && d["node"]["history_config"]["max_primary_shards"].as<uint64_t>() == 0)
            {
                LOG_ERROR << "'max_primary_shards' cannot be zero in history=custom mode.";
                return -1;
            }
        }

        // Mesh
        {
            if (config.mesh.idle_timeout.has_value())
                d["mesh"]["idle_timeout"] = config.mesh.idle_timeout.value();

            if (!config.mesh.known_peers.empty())
            {
                jsoncons::ojson known_peers(jsoncons::json_array_arg);
                for (auto &peer : config.mesh.known_peers)
                    known_peers.push_back(peer.host_address + ":" + std::to_string(peer.port));
                d["mesh"]["known_peers"] = known_peers;
            }

            if (config.mesh.msg_forwarding.has_value())
                d["mesh"]["msg_forwarding"] = config.mesh.msg_forwarding.value();

            if (config.mesh.max_connections.has_value())
                d["mesh"]["max_connections"] = config.mesh.max_connections.value();

            if (config.mesh.max_known_connections.has_value())
                d["mesh"]["max_known_connections"] = config.mesh.max_known_connections.value();

            if (config.mesh.max_in_connections_per_host.has_value())
                d["mesh"]["max_in_connections_per_host"] = config.mesh.max_in_connections_per_host.value();

            if (config.mesh.max_bytes_per_msg.has_value())
                d["mesh"]["max_bytes_per_msg"] = config.mesh.max_bytes_per_msg.value();

            if (config.mesh.max_bytes_per_min.has_value())
                d["mesh"]["max_bytes_per_min"] = config.mesh.max_bytes_per_min.value();

            if (config.mesh.max_bad_msgs_per_min.has_value())
                d["mesh"]["max_bad_msgs_per_min"] = config.mesh.max_bad_msgs_per_min.value();

            if (config.mesh.max_bad_msgsigs_per_min.has_value())
                d["mesh"]["max_bad_msgsigs_per_min"] = config.mesh.max_bad_msgsigs_per_min.value();

            if (config.mesh.max_dup_msgs_per_min.has_value())
                d["mesh"]["max_dup_msgs_per_min"] = config.mesh.max_dup_msgs_per_min.value();

            if (config.mesh.peer_discovery.enabled.has_value())
                d["mesh"]["peer_discovery"]["enabled"] = config.mesh.peer_discovery.enabled.value();

            if (config.mesh.peer_discovery.interval.has_value())
                d["mesh"]["peer_discovery"]["interval"] = config.mesh.peer_discovery.interval.value();
        }

        // User
        {
            if (config.user.idle_timeout.has_value())
                d["user"]["idle_timeout"] = config.user.idle_timeout.value();

            if (config.user.max_bytes_per_msg.has_value())
                d["user"]["max_bytes_per_msg"] = config.user.max_bytes_per_msg.value();

            if (config.user.max_bytes_per_min.has_value())
                d["user"]["max_bytes_per_min"] = config.user.max_bytes_per_min.value();

            if (config.user.max_bad_msgs_per_min.has_value())
                d["user"]["max_bad_msgs_per_min"] = config.user.max_bad_msgs_per_min.value();

            if (config.user.max_connections.has_value())
                d["user"]["max_connections"] = config.user.max_connections.value();

            if (config.user.max_in_connections_per_host.has_value())
                d["user"]["max_in_connections_per_host"] = config.user.max_in_connections_per_host.value();

            if (config.user.concurrent_read_requests.has_value())
                d["user"]["concurrent_read_requests"] = config.user.concurrent_read_requests.value();
        }

        // Hpfs
        {
            if (!config.hpfs.log.log_level.empty())
                d["hpfs"]["log"]["log_level"] = config.hpfs.log.log_level;
        }

        // Log
        {
            if (!config.log.log_level.empty())
                d["log"]["log_level"] = config.log.log_level;

            if (config.log.max_mbytes_per_file.has_value())
                d["log"]["max_mbytes_per_file"] = config.log.max_mbytes_per_file.value();

            if (config.log.max_file_count.has_value())
                d["log"]["max_file_count"] = config.log.max_file_count.value();

            if (!config.log.loggers.empty())
            {
                jsoncons::ojson loggers(jsoncons::json_array_arg);
                for (auto &log : config.log.loggers)
                    loggers.push_back(log);
                d["log"]["loggers"] = loggers;
            }
        }
        return 0;
    }

    /**
     * Create new user and install dependencies and populate id and username.
     * @param user_id Uid of the created user to be populated.
     * @param username Username of the created user to be populated.
     * @param max_cpu_us CPU quota allowed for this user.
     * @param max_mem_kbytes Memory quota allowed for this user.
     * @param max_swap_kbytes Swap memory quota allowed for this user.
     * @param storage_kbytes Disk quota allowed for this user.
     * @param instance_ports Ports assigned to the instance.
     */
    int install_user(
        std::string &install_error, int &user_id, std::string &username, const size_t max_cpu_us, const size_t max_mem_kbytes, const size_t max_swap_kbytes, const size_t storage_kbytes,
        std::string_view container_name, const ports instance_ports, std::string_view docker_image, std::string_view outbound_ipv6, std::string_view outbound_net_interface, std::string_view owner_pubkey)
    {
        const std::string max_cpu_str = std::to_string(max_cpu_us);
        const std::string max_mem_str = std::to_string(max_mem_kbytes);
        const std::string max_swap_str = std::to_string(max_swap_kbytes);
        const std::string storage_str = std::to_string(storage_kbytes);
        const std::string uid_str = std::to_string(contract_ugid.uid);
        const std::string gid_str = std::to_string(contract_ugid.gid);
        const std::string peer_port_str = std::to_string(instance_ports.peer_port);
        const std::string user_port_str = std::to_string(instance_ports.user_port);
        const std::string gp_tcp_str = std::to_string(instance_ports.gp_tcp_port_start);
        const std::string gp_udp_str = std::to_string(instance_ports.gp_udp_port_start);
        const std::vector<std::string_view> input_params = {
            max_cpu_str,
            max_mem_str,
            max_swap_str,
            storage_str,
            container_name,
            uid_str,
            gid_str,
            peer_port_str,
            user_port_str,
            gp_tcp_str,
            gp_udp_str,
            docker_image,
            conf::cfg.docker.registry_address,
            outbound_ipv6,
            outbound_net_interface,
            owner_pubkey};
        std::vector<std::string> output_params;
        if (util::execute_bash_file(conf::ctx.user_install_sh, output_params, input_params) == -1)
        {
            install_error = USER_INSTALL_ERROR;
            return -1;
        }

        if (output_params.empty())
        {
            LOG_ERROR << "User creation error : empty output from user-install.sh";
            install_error = USER_INSTALL_ERROR;
            return -1;
        }

        if (strncmp(output_params.at(output_params.size() - 1).data(), "INST_SUC", 8) == 0) // If success.
        {
            if (output_params.size() < 2 || util::stoi(output_params.at(0), user_id) == -1)
            {
                LOG_ERROR << "Create user error: Invalid user id.";
                install_error = USER_INSTALL_ERROR;
                return -1;
            }
            username = output_params.at(1);
            LOG_INFO << "Created new user : " << username << ", uid : " << user_id;
            return 0;
        }
        else if (strncmp(output_params.at(output_params.size() - 1).data(), "INST_ERR", 8) == 0) // If error.
        {
            const std::string error = output_params.at(0);
            install_error = map_install_error_code(error);
            LOG_ERROR << "User creation error : " << error << " -> " << install_error;
            return -1;
        }
        else
        {
            const std::string error = output_params.at(0);
            install_error = map_install_error_code(error);
            LOG_ERROR << "Unknown user creation error : " << error << " -> " << install_error;
            return -1;
        }
    }

    /**
     * Delete the given user and remove dependencies.
     * @param username Username of the user to be deleted.
     * @param instance_ports Ports assigned to the instance.
     * @param instance_name Name of the instance.
     */
    int uninstall_user(std::string_view username, const ports assigned_ports, std::string_view instance_name)
    {
        const std::string peer_port_str = std::to_string(assigned_ports.peer_port);
        const std::string user_port_str = std::to_string(assigned_ports.user_port);
        const std::string gp_tcp_str = std::to_string(assigned_ports.gp_tcp_port_start);
        const std::string gp_udp_str = std::to_string(assigned_ports.gp_udp_port_start);
        const std::vector<std::string_view> input_params = {
            username,
            peer_port_str,
            user_port_str,
            gp_tcp_str,
            gp_udp_str,
            instance_name};
        std::vector<std::string> output_params;
        if (util::execute_bash_file(conf::ctx.user_uninstall_sh, output_params, input_params) == -1)
            return -1;

        // const std::string contract_dir = util::get_user_contract_dir(info.username, container_name);
        if (strncmp(output_params.at(output_params.size() - 1).data(), "UNINST_SUC", 8) == 0) // If success.
        {
            LOG_INFO << "Deleted the user : " << username;
            return 0;
        }
        if (strncmp(output_params.at(output_params.size() - 1).data(), "UNINST_ERR", 8) == 0) // If error.
        {
            const std::string error = output_params.at(0);
            LOG_ERROR << "User removing error : " << error;
            return -1;
        }
        else
        {
            const std::string error = output_params.at(0);
            LOG_ERROR << "Unknown user removing error : " << error;
            return -1;
        }
    }

    /**
     * Get the instance list except destroyed instances from the database.
     * @param instances List of instances to be populated.
     */
    void get_instance_list(std::vector<hp::instance_info> &instances)
    {
        sqlite::get_instance_list(db, instances);
    }

    /**
     * Get the leases list from message board database.
     * @param leases List of leases to be populated.
     */
    void get_lease_list(std::vector<hp::lease_info> &leases)
    {
        const std::string db_mb_path = conf::ctx.data_dir + "/mb-xrpl/mb-xrpl.sqlite";
        if (sqlite::open_db(db_mb_path, &db_mb, true) == -1)
        {
            LOG_ERROR << "Error preparing messageboard database in " << db_mb_path;
            return;
        }
        sqlite::get_lease_list(db_mb, leases);
        sqlite::close_db(&db_mb);
    }

    /**
     * Get the instance with given name from the database, skip if destroyed.
     * @param error_msg Error message if any.
     * @param container_name Name of the instance
     * @param instance Instance info ref to be populated.
     * @return 0 on success and -1 on error.
     */
    int get_instance(std::string &error_msg, std::string_view container_name, hp::instance_info &instance)
    {
        if (sqlite::get_instance(db, container_name, instance) == -1)
        {
            error_msg = DOCKER_CONTAINER_NOT_FOUND;
            LOG_ERROR << "No instace with name: " << container_name << ".";
            return -1;
        }

        return 0;
    }
    /**
     * Populate the given vector with vacant ports which are not already assigned.
     * @param vacant_ports Ports vector to hold port pairs from database.
     */
    void get_vacant_ports_list(std::vector<hp::ports> &vacant_ports)
    {
        const int gp_tcp_port_count = 2;
        const int gp_udp_port_count = 2;

        // get all instances
        std::vector<hp::instance_info> instances;
        get_instance_list(instances);

        // no instances
        if (instances.empty())
        {
            return;
        }

        // Get the max instance
        const std::vector<hp::instance_info>::iterator element_max_peer_port = std::max_element(instances.begin(), instances.end(),
                                                                                                [](const hp::instance_info &a, const hp::instance_info &b)
                                                                                                {
                                                                                                    return (uint16_t)(a.assigned_ports.user_port) < (uint16_t)(b.assigned_ports.user_port);
                                                                                                });

        ports init_ports = {(uint16_t)(conf::cfg.hp.init_peer_port), (uint16_t)(conf::cfg.hp.init_user_port), (uint16_t)(conf::cfg.hp.init_gp_tcp_port), (uint16_t)(conf::cfg.hp.init_gp_udp_port)};

        // Keep increasing init port (peer port) until it reaches max port
        // If init port values did not match with an item in the instances list, add init port values to vacant ports list.
        while (init_ports.peer_port < element_max_peer_port->assigned_ports.peer_port)
        {

            bool is_item_available = std::find_if(instances.begin(), instances.end(), [init_ports](const instance_info &instance)
                                                  { return instance.assigned_ports.peer_port == init_ports.peer_port; }) != instances.end();

            if (!is_item_available)
            {
                vacant_ports.push_back(init_ports);
            }

            init_ports.peer_port++;
            init_ports.user_port++;
            init_ports.gp_tcp_port_start += gp_tcp_port_count;
            init_ports.gp_udp_port_start += gp_udp_port_count;
        }
    }
    /**
     * Check whether the cgroup v2 (unified hierarchy) is mounted. Hybrid setups are treated as cgroup v1
     * since the cpu and memory controllers are attached to the v1 hierarchies.
     * @return true if cgroup v2 is mounted otherwise false.
     */
    bool is_cgroup_v2()
    {
        struct statfs buf;
        if (statfs(CGROUP_ROOT_DIR, &buf) == -1)
        {
            LOG_ERROR << errno << ": Error checking the cgroup filesystem type.";
            return false;
        }

        return buf.f_type == CGROUP2_SUPER_MAGIC;
    }

    /**
     * Check whether cpu and memory controllers are available in cgroup v2. Resource limits are applied using
     * systemd user slices, So the controllers need to be available in the root cgroup.
     * @return true if available otherwise false.
     */
    bool cgroup_v2_ready()
    {
        const int fd = open(CGROUP_V2_CONTROLLERS, O_RDONLY);
        if (fd == -1)
        {
            LOG_ERROR << errno << ": Error opening the cgroup controllers file.";
            return false;
        }

        // cgroupfs files report st_size as 0, So we read until EOF instead of using util::read_from_fd.
        std::string buf;
        char chunk[256];
        ssize_t res;
        while ((res = read(fd, chunk, sizeof(chunk))) > 0)
            buf.append(chunk, res);

        if (res == -1)
        {
            LOG_ERROR << errno << ": Error reading the cgroup controllers file.";
            close(fd);
            return false;
        }

        close(fd);

        if (!std::regex_search(buf, std::regex(CGROUP_V2_CPU_REGEXP)) || !std::regex_search(buf, std::regex(CGROUP_V2_MEM_REGEXP)))
        {
            LOG_ERROR << "Cgroup cpu or memory controller is not available.";
            return false;
        }

        return true;
    }

    /**
     * Check whether cgrules service is running and configured (cgroup v1).
     * @return true if active and configured otherwise false.
     */
    bool cgroup_v1_ready()
    {
        char buffer[20];

        if (util::execute_bash_cmd(CGRULE_ACTIVE, buffer, 20) == -1)
            return false;

        // Check cgrules service status is active.
        if (strncmp(buffer, "active", 6) != 0)
        {
            LOG_ERROR << "Cgrules service is inactive.";
            return false;
        }

        // Check cgrules cpu and memory mounts exist.
        if (!util::is_dir_exists(CGRULE_CPU_DIR) || !util::is_dir_exists(CGRULE_MEM_DIR))
        {
            LOG_ERROR << "Cgrules cpu or memory mounts does not exist.";
            return false;
        }

        // Check cgrules config exist and configured.
        int fd = open(CGRULE_CONF, O_RDONLY);
        if (fd == -1)
        {
            LOG_ERROR << errno << ": Error opening the cgrules config file.";
            return false;
        }

        std::string buf;
        if (util::read_from_fd(fd, buf, 0) == -1)
        {
            LOG_ERROR << errno << ": Error reading the cgrules config file.";
            close(fd);
            return false;
        }

        close(fd);

        if (!std::regex_search(buf, std::regex(CGRULE_REGEXP)))
        {
            LOG_ERROR << "Cgrules config entry does not exist.";
            return false;
        }

        return true;
    }

    /**
     * Check whether there's a pending reboot and cgroups are configured for resource limiting.
     * @return true if ready otherwise false.
     */
    bool system_ready()
    {
        if (is_cgroup_v2() ? !cgroup_v2_ready() : !cgroup_v1_ready())
            return false;

        // Check there's a pending reboot.
        if (util::is_file_exists(REBOOT_FILE))
        {
            const int fd = open(REBOOT_FILE, O_RDONLY);
            if (fd == -1)
            {
                LOG_ERROR << errno << ": Error opening the reboot file.";
                return false;
            }

            std::string buf;
            if (util::read_from_fd(fd, buf, 0) == -1)
            {
                LOG_ERROR << errno << ": Error reading the reboot file.";
                close(fd);
                return false;
            }

            close(fd);

            if (std::regex_search(buf, std::regex(REBOOT_REGEXP)))
            {
                LOG_ERROR << "There's a pending reboot.";
                return false;
            }
        }

        return true;
    }
} // namespace hp
