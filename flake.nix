{
  description = "A flake for aiometadata";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    let
      perSystem = flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs {
          inherit system;
          config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs.lib.getName pkg) [ "aiometadata" ];
        };
        packageJson = builtins.fromJSON (builtins.readFile ./package.json);
        fsl11Alv2 = {
          spdxId = "FSL-1.1-ALv2";
          shortName = "FSL-1.1-ALv2";
          fullName = "Functional Source License, Version 1.1, ALv2 Future License";
          url = "https://fsl.software/";
          free = false;
          redistributable = true;
        };
        aiometadata = pkgs.buildNpmPackage {
          pname = "aiometadata";
          version = packageJson.version;

          src = ./.;

          nodejs = pkgs.nodejs_24;

          # Override configurePhase so stdenv doesn't try to execute the `configure/` frontend directory,
          # while still running postConfigureHooks (needed by importNpmLock.npmConfigHook)
          configurePhase = ''
            runHook preConfigure
            runHook postConfigure
          '';

          # Read integrity hashes directly from package-lock.json so upstream dep updates need no manual hash bumps
          npmDeps = pkgs.importNpmLock {
            npmRoot = ./.;
          };
          npmConfigHook = pkgs.importNpmLock.hooks.npmConfigHook.override {
            nodejs = pkgs.nodejs_24;
          };

          buildPhase = ''
            runHook preBuild
            npm run build
            npm run build:backend
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall

            # Drop devDependencies to match the production Docker image
            npm prune --omit=dev

            mkdir -p $out/lib/aiometadata

            # Backend + frontend build output
            cp -r dist $out/lib/aiometadata/

            # Runtime assets
            cp -r addon $out/lib/aiometadata/
            cp -r public $out/lib/aiometadata/

            # Production dependencies
            cp -r node_modules $out/lib/aiometadata/

            # Runtime app root files (runtimePaths.js checks for package.json in cwd)
            cp package.json $out/lib/aiometadata/
            cp package-lock.json $out/lib/aiometadata/

            # License/notice files
            cp LICENSE LICENSE-FSL.md LICENSING.md NOTICE TRADEMARKS.md THIRD_PARTY_NOTICES.txt $out/lib/aiometadata/
            cp -r LICENSES $out/lib/aiometadata/

            # Wrapper: run from a writable runtime dir so addon/data can be written,
            # while symlinking immutable app files from the Nix store so upgrades apply automatically.
            mkdir -p $out/bin
            cat > $out/bin/aiometadata <<'EOF'
            #!@runtimeShell@
            set -euo pipefail

            export PATH="@coreutils@/bin''${PATH:+:$PATH}"
            export NODE_ENV="''${NODE_ENV:-production}"
            export UV_THREADPOOL_SIZE="''${UV_THREADPOOL_SIZE:-16}"
            export DOTENV_CONFIG_QUIET="''${DOTENV_CONFIG_QUIET:-true}"

            APP_STORE="@out@/lib/aiometadata"
            RUNTIME_DIR="''${AIOMETADATA_RUNTIME_DIR:-''${XDG_DATA_HOME:-$HOME/.local/share}/aiometadata}"

            mkdir -p "$RUNTIME_DIR/addon/data"

            # Refresh symlinks to immutable store files on every start so upgrades take effect
            for entry in dist public node_modules package.json package-lock.json \
              LICENSE LICENSE-FSL.md LICENSING.md NOTICE TRADEMARKS.md THIRD_PARTY_NOTICES.txt LICENSES; do
              ln -sfn "$APP_STORE/$entry" "$RUNTIME_DIR/$entry"
            done

            # Refresh symlinks inside addon/ while keeping addon/data writable and persistent
            for existing in "$RUNTIME_DIR/addon"/*; do
              if [ -L "$existing" ] && [ ! -e "$existing" ]; then
                rm -f "$existing"
              fi
            done
            for item in "$APP_STORE/addon"/*; do
              name="$(basename "$item")"
              if [ "$name" = "data" ]; then
                continue
              fi
              ln -sfn "$item" "$RUNTIME_DIR/addon/$name"
            done

            cd "$RUNTIME_DIR"
            exec "@nodejs@/bin/node" "$RUNTIME_DIR/dist/server/server.js" "$@"
            EOF

            substituteInPlace $out/bin/aiometadata \
              --replace-fail '@runtimeShell@' "${pkgs.runtimeShell}" \
              --replace-fail '@coreutils@' "${pkgs.coreutils}" \
              --replace-fail '@out@' "$out" \
              --replace-fail '@nodejs@' "${pkgs.nodejs_24}"
            chmod +x $out/bin/aiometadata

            runHook postInstall
          '';

          meta = with pkgs.lib; {
            description = "Metadata provider for Stremio";
            homepage = "https://github.com/cedya77/aiometadata";
            license = [ licenses.agpl3Plus fsl11Alv2 ];
            mainProgram = "aiometadata";
          };
        };
      in
      {
        packages = {
          inherit aiometadata;
          default = aiometadata;
        };

        devShells.default = pkgs.mkShell {
          packages = [ pkgs.nodejs_24 ];

          shellHook = ''
            if [ -f .env ]; then
              set -a
              source .env
              set +a
              echo "✓ Loaded .env"
            else
              echo "⚠ No .env found"
            fi
          '';
        };
      });

      nixosModule = { config, lib, pkgs, ... }:
        let
          cfg = config.services.aiometadata;
          ociBackend = config.virtualisation.oci-containers.backend;
          ociBin =
            if ociBackend == "docker"
            then "${config.virtualisation.docker.package}/bin/docker"
            else "${config.virtualisation.podman.package}/bin/podman";
          jikanNetwork = "aiometadata-jikan";

          toEnvValue = v:
            if builtins.isBool v then lib.boolToString v
            else toString v;

          redisUrl =
            if cfg.redis.url != null then cfg.redis.url
            else if cfg.redis.createLocally then "redis://127.0.0.1:${toString cfg.redis.port}"
            else null;

          lumiereUrl =
            if cfg.lumiereDb.url != null then cfg.lumiereDb.url
            else if cfg.lumiereDb.createLocally then "http://127.0.0.1:${toString cfg.lumiereDb.port}"
            else null;

          jikanUrl =
            if cfg.jikan.apiBase != null then cfg.jikan.apiBase
            else if cfg.jikan.createLocally then "http://127.0.0.1:${toString cfg.jikan.port}/v4"
            else null;

          readWritePaths =
            lib.optional (cfg.dataDir != "/var/lib/aiometadata") cfg.dataDir
            ++ lib.optional (cfg.imageCache.dir != null) cfg.imageCache.dir;

          startScript = pkgs.writeShellScript "aiometadata-start" ''
            set -euo pipefail
            ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: _: ''
              export ${name}="$(< "$CREDENTIALS_DIRECTORY/${name}")"
            '') cfg.secretFiles)}
            exec ${lib.getExe cfg.package}
          '';

          # Query builder patch required for self-hosted Jikan under RoadRunner (see docs/self-hosted-jikan.md)
          jikanRepositoryQuery = pkgs.writeText "RepositoryQuery.php" ''
            <?php

            namespace App\Support;

            use App\Contracts\RepositoryQuery as RepositoryQueryContract;
            use Illuminate\Contracts\Database\Query\Builder;
            use Illuminate\Support\Collection;
            use Laravel\Scout\Builder as ScoutBuilder;

            class RepositoryQuery extends RepositoryQueryBase implements RepositoryQueryContract
            {
                public function filter(Collection $params): Builder|ScoutBuilder
                {
                    return $this->queryable(true)->filter($params);
                }

                public function search(string $keywords, ?\Closure $callback = null): ScoutBuilder
                {
                    return $this->searchable($keywords, $callback, true);
                }

                public function where(string $key, mixed $value): Builder
                {
                    return $this->queryable(true)->where($key, $value);
                }
            }
          '';

          # MongoDB user & index bootstrap for self-hosted Jikan (see docs/self-hosted-jikan.md)
          jikanMongoInit = pkgs.writeText "mongo-init.js" ''
            const userToCreate = fs.readFileSync('/run/secrets/jikan_db_username', 'utf8').trim();
            const userPassword = fs.readFileSync('/run/secrets/jikan_db_password', 'utf8').trim();
            db = db.getSiblingDB("admin");
            db.createUser({ user: userToCreate, pwd: userPassword, roles: [{ role: "readWrite", db: "jikan" }] });
            db = db.getSiblingDB("jikan");
            db.createUser({ user: userToCreate, pwd: userPassword, roles: [{ role: "readWrite", db: "jikan" }] });

            const fields = [
              "aired", "airing", "episodes", "members", "favorites", "popularity", "rank",
              "rating", "score", "scored_by", "status", "type", "source",
              "title", "title_english", "title_japanese", "title_synonyms",
              "demographics.mal_id", "explicit_genres.mal_id", "genres.mal_id",
              "licensors.mal_id", "producers.mal_id", "studios.mal_id", "themes.mal_id",
              "aired.from", "aired.to",
            ];
            fields.forEach(f => db.anime.createIndex({ [f]: 1 }, { name: f }));
            db.anime.createIndex({ mal_id: 1 }, { name: "mal_id", unique: true });
            db.anime.createIndex(
              { title: "text", title_japanese: "text" },
              { name: "search", weights: { title: 50, title_japanese: 5 } }
            );
            print("anime indexes created: " + db.anime.getIndexes().length);
          '';
        in
        {
          options.services.aiometadata = {
            enable = lib.mkEnableOption "AIOMetadata Stremio metadata addon";

            package = lib.mkOption {
              type = lib.types.package;
              default = self.packages.${pkgs.stdenv.hostPlatform.system}.aiometadata;
              defaultText = lib.literalExpression "inputs.aiometadata.packages.\${pkgs.stdenv.hostPlatform.system}.aiometadata";
              description = "The aiometadata package to use.";
            };

            user = lib.mkOption {
              type = lib.types.str;
              default = "aiometadata";
              description = "User account under which aiometadata runs.";
            };

            group = lib.mkOption {
              type = lib.types.str;
              default = "aiometadata";
              description = "Group under which aiometadata runs.";
            };

            port = lib.mkOption {
              type = lib.types.port;
              default = 3232;
              description = "Port on which aiometadata listens (`PORT`).";
            };

            hostName = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "https://aiometadata.example.com";
              description = ''
                Public URL where AIOMetadata is reachable (`HOST_NAME`).
                May be left null if supplied via `environmentFiles` or `settings`.
              '';
            };

            openFirewall = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Whether to open the firewall for `services.aiometadata.port`.";
            };

            dataDir = lib.mkOption {
              type = lib.types.str;
              default = "/var/lib/aiometadata";
              description = "Writable runtime directory (`AIOMETADATA_RUNTIME_DIR`) storing `addon/data`.";
            };

            databaseUri = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = "sqlite://addon/data/db.sqlite";
              example = "sqlite://addon/data/db.sqlite";
              description = ''
                Database connection URI (`DATABASE_URI`).
                If your URI contains a password (e.g. PostgreSQL), prefer setting `DATABASE_URI`
                via `secretFiles` or `environmentFiles` instead of putting credentials in the Nix store.
              '';
            };

            redis = {
              createLocally = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Whether to run a local dedicated Redis instance (`services.redis.servers.aiometadata`).";
              };

              port = lib.mkOption {
                type = lib.types.port;
                default = 6379;
                description = "Port for the local Redis instance when `redis.createLocally` is enabled.";
              };

              url = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "redis://127.0.0.1:6379";
                description = ''
                  Redis connection URL (`REDIS_URL`).
                  Defaults to `redis://127.0.0.1:<redis.port>` when `redis.createLocally` is true.
                  If it contains a password, prefer setting `REDIS_URL` via `secretFiles` or `environmentFiles`.
                '';
              };
            };

            imageCache = {
              enable = lib.mkEnableOption "built-in disk and memory image cache (`ENABLE_BUILTIN_POSTER_CACHE`)";

              dir = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "/var/cache/aiometadata-posters";
                description = "Optional directory override for cached images (`POSTER_CACHE_DIR`).";
              };

              maxSize = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "10g";
                description = "Disk budget for cached images (`POSTER_CACHE_MAX_SIZE`).";
              };

              memorySize = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "128m";
                description = "RAM budget for hottest cached images (`POSTER_CACHE_MEMORY_SIZE`).";
              };

              ttlDays = lib.mkOption {
                type = lib.types.nullOr (lib.types.oneOf [ lib.types.int lib.types.float lib.types.str ]);
                default = null;
                example = 30;
                description = "How long cached images stay fresh in days (`POSTER_CACHE_TTL_DAYS`).";
              };

              inactiveDays = lib.mkOption {
                type = lib.types.nullOr lib.types.int;
                default = null;
                example = 30;
                description = "Drop cached images not requested for this many days (`POSTER_CACHE_INACTIVE_DAYS`).";
              };

              backgrounds = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Cache background artwork (`POSTER_CACHE_BACKGROUNDS`).";
              };

              landscapePosters = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Cache landscape poster artwork (`POSTER_CACHE_LANDSCAPE_POSTERS`).";
              };

              logos = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Cache logo artwork (`POSTER_CACHE_LOGOS`).";
              };

              thumbnails = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Cache episode thumbnails (`POSTER_CACHE_THUMBNAILS`).";
              };

              cast = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Cache cast headshots (`POSTER_CACHE_CAST`).";
              };

              collections = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Cache collection artwork (`POSTER_CACHE_COLLECTIONS`).";
              };

              processedImages = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Cache addon-rendered images (`POSTER_CACHE_PROCESSED_IMAGES`).";
              };

              proxyPrefixUrl = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "https://poster-cache.example.com";
                description = "External caching proxy public URL (`POSTER_PROXY_PREFIX_URL`). Leave null when using the built-in cache.";
              };

              warmupUrl = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "http://127.0.0.1:8888";
                description = "Internal URL for server-side image warming (`POSTER_WARMUP_URL`).";
              };
            };

            lumiereDb = {
              createLocally = lib.mkEnableOption "running a local LumiereDB container via `virtualisation.oci-containers`";

              url = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "http://127.0.0.1:8000";
                description = ''
                  LumiereDB API URL (`LUMIERE_API_BASE`).
                  Defaults to `http://127.0.0.1:<lumiereDb.port>` when `lumiereDb.createLocally` is true.
                '';
              };

              image = lib.mkOption {
                type = lib.types.str;
                default = "ghcr.io/0xconstant1/lumiere-db:latest";
                description = "OCI image for LumiereDB.";
              };

              port = lib.mkOption {
                type = lib.types.port;
                default = 8000;
                description = "Loopback port published for the local LumiereDB container.";
              };

              dataDir = lib.mkOption {
                type = lib.types.str;
                default = "/var/lib/lumiere-db";
                description = "Persistent data directory mounted at `/data` in LumiereDB (~5 GB required).";
              };

              suggestEnabled = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Enable `/search/suggest` for Jellyfin search hints (`SUGGEST_ENABLED`).";
              };

              cacheMaxBytes = lib.mkOption {
                type = lib.types.str;
                default = "256MB";
                description = "RAM budget for LumiereDB's result cache (`CACHE_MAX_BYTES`).";
              };

              etlPollInterval = lib.mkOption {
                type = lib.types.str;
                default = "1h";
                description = "How often LumiereDB checks IMDb datasets for updates (`ETL_POLL_INTERVAL`).";
              };

              etlRebuildWindow = lib.mkOption {
                type = lib.types.str;
                default = "";
                example = "02:00-06:00";
                description = "Quiet-hours window for routine index rebuilds (`ETL_REBUILD_WINDOW`).";
              };

              timeZone = lib.mkOption {
                type = lib.types.str;
                default = "UTC";
                description = "Time zone used by LumiereDB (`TZ`).";
              };

              extraEnvironment = lib.mkOption {
                type = lib.types.attrsOf lib.types.str;
                default = { };
                description = "Additional environment variables for the LumiereDB container.";
              };

              extraOptions = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Extra CLI arguments passed to the LumiereDB OCI container.";
              };
            };

            jikan = {
              enable = lib.mkOption {
                type = lib.types.nullOr lib.types.bool;
                default = null;
                description = "Toggle MAL/Jikan catalogs, search, and metadata (`JIKAN_ENABLED`). Leave null for the default (`true`).";
              };

              apiBase = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "http://127.0.0.1:8080/v4";
                description = ''
                  Jikan v4 compatible API base URL (`JIKAN_API_BASE`).
                  Defaults to `http://127.0.0.1:<jikan.port>/v4` when `jikan.createLocally` is true.
                '';
              };

              pageSize = lib.mkOption {
                type = lib.types.nullOr lib.types.int;
                default = null;
                example = 50;
                description = "Items per page for MAL/Jikan catalogs (`MAL_PAGE_SIZE`, keep `<= maxResultsPerPage`).";
              };

              createLocally = lib.mkEnableOption "running a local self-hosted Jikan API stack via `virtualisation.oci-containers`";

              port = lib.mkOption {
                type = lib.types.port;
                default = 8080;
                description = "Loopback port published for the local `jikan_rest` container.";
              };

              dataDir = lib.mkOption {
                type = lib.types.str;
                default = "/var/lib/aiometadata-jikan";
                description = "Base directory storing MongoDB, Redis, and Typesense data for self-hosted Jikan.";
              };

              maxResultsPerPage = lib.mkOption {
                type = lib.types.int;
                default = 50;
                description = "Value of `MAX_RESULTS_PER_PAGE` passed to `jikan_rest`.";
              };

              images = {
                rest = lib.mkOption {
                  type = lib.types.str;
                  default = "docker.io/jikanme/jikan-rest:latest";
                  description = "OCI image for `jikan_rest`.";
                };
                mongo = lib.mkOption {
                  type = lib.types.str;
                  default = "docker.io/mongo:focal";
                  description = "OCI image for Jikan's MongoDB instance.";
                };
                redis = lib.mkOption {
                  type = lib.types.str;
                  default = "docker.io/redis:6-alpine";
                  description = "OCI image for Jikan's Redis instance.";
                };
                typesense = lib.mkOption {
                  type = lib.types.str;
                  default = "docker.io/typesense/typesense:0.24.1";
                  description = "OCI image for Jikan's Typesense instance.";
                };
              };

              secrets = {
                dbUsernameFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Path to file containing Jikan MongoDB username (must be readable by container UID 10001).";
                };
                dbPasswordFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Path to file containing Jikan MongoDB password (must be readable by container UID 10001).";
                };
                dbAdminUsernameFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Path to file containing Jikan MongoDB root/admin username.";
                };
                dbAdminPasswordFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Path to file containing Jikan MongoDB root/admin password.";
                };
                redisPasswordFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Path to file containing Jikan Redis password (must be readable by container UID 10001).";
                };
                typesenseApiKeyFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Path to file containing Jikan Typesense API key (must be readable by container UID 10001).";
                };
              };
            };

            settings = lib.mkOption {
              type = lib.types.attrsOf (lib.types.oneOf [ lib.types.str lib.types.int lib.types.bool ]);
              default = { };
              example = {
                LOG_LEVEL = "info";
                CATALOG_TTL = 86400;
              };
              description = ''
                Non-secret environment variables passed to AIOMetadata.
                Do NOT place API keys or secrets here (they would be world-readable in `/nix/store`);
                use `secretFiles` or `environmentFiles` instead.
              '';
            };

            environmentFiles = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              example = [ "/run/secrets/aiometadata.env" ];
              description = ''
                List of paths to systemd `EnvironmentFile` files containing `KEY=VALUE` pairs.
                Read by systemd as root before dropping privileges, so files may remain `root:root` `0400`.
              '';
            };

            secretFiles = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              example = {
                BUILT_IN_TMDB_API_KEY = "/run/secrets/tmdb_api_key";
                BUILT_IN_TVDB_API_KEY = "/run/secrets/tvdb_api_key";
                ADMIN_KEY = "/run/secrets/admin_key";
              };
              description = ''
                Attribute set mapping environment variable names to runtime secret file paths.
                Loaded via systemd `LoadCredential` so secret files can stay `root:root` `0400`
                and never enter `/nix/store`.
              '';
            };
          };

          config = lib.mkIf cfg.enable {
            assertions =
              (lib.mapAttrsToList (name: _: {
                assertion = builtins.match "^[A-Za-z_][A-Za-z0-9_]*$" name != null;
                message = "services.aiometadata.secretFiles: '${name}' is not a valid environment variable name.";
              }) cfg.secretFiles)
              ++ lib.optionals cfg.jikan.createLocally (
                lib.mapAttrsToList (name: val: {
                  assertion = val != null;
                  message = "services.aiometadata.jikan.secrets.${name} must be set when services.aiometadata.jikan.createLocally is true.";
                }) cfg.jikan.secrets
              );

            users.users = lib.mkIf (cfg.user == "aiometadata") {
              aiometadata = {
                isSystemUser = true;
                group = cfg.group;
                home = cfg.dataDir;
              };
            };

            users.groups = lib.mkIf (cfg.group == "aiometadata") {
              aiometadata = { };
            };

            networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];

            services.redis.servers.aiometadata = lib.mkIf cfg.redis.createLocally {
              enable = true;
              port = cfg.redis.port;
              appendOnly = true;
              save = [ [ 3600 1 ] ];
            };

            systemd.tmpfiles.rules =
              lib.optional (cfg.dataDir != "/var/lib/aiometadata") "d '${cfg.dataDir}' 0750 ${cfg.user} ${cfg.group} -"
              ++ lib.optional (cfg.imageCache.dir != null) "d '${cfg.imageCache.dir}' 0750 ${cfg.user} ${cfg.group} -"
              ++ lib.optional cfg.lumiereDb.createLocally "d '${cfg.lumiereDb.dataDir}' 0755 65532 65532 -"
              ++ lib.optionals cfg.jikan.createLocally [
                "d '${cfg.jikan.dataDir}' 0755 root root -"
                "d '${cfg.jikan.dataDir}/mongo' 0755 root root -"
                "d '${cfg.jikan.dataDir}/redis' 0755 root root -"
                "d '${cfg.jikan.dataDir}/typesense' 0755 root root -"
              ];

            virtualisation.oci-containers.containers = lib.mkMerge [
              (lib.mkIf cfg.lumiereDb.createLocally {
                lumiere-db = {
                  image = cfg.lumiereDb.image;
                  ports = [ "127.0.0.1:${toString cfg.lumiereDb.port}:${toString cfg.lumiereDb.port}" ];
                  volumes = [ "${cfg.lumiereDb.dataDir}:/data" ];
                  environment = {
                    PORT = toString cfg.lumiereDb.port;
                    ETL_POLL_INTERVAL = cfg.lumiereDb.etlPollInterval;
                    ETL_REBUILD_WINDOW = cfg.lumiereDb.etlRebuildWindow;
                    TZ = cfg.lumiereDb.timeZone;
                    CACHE_MAX_BYTES = cfg.lumiereDb.cacheMaxBytes;
                    SUGGEST_ENABLED = lib.boolToString cfg.lumiereDb.suggestEnabled;
                  } // cfg.lumiereDb.extraEnvironment;
                  extraOptions = [ "--stop-timeout=75" ] ++ cfg.lumiereDb.extraOptions;
                };
              })

              (lib.mkIf cfg.jikan.createLocally {
                jikan-mongo = {
                  image = cfg.jikan.images.mongo;
                  cmd = [ "--wiredTigerCacheSizeGB" "0.5" ];
                  environment = {
                    MONGO_INITDB_ROOT_USERNAME_FILE = "/run/secrets/jikan_db_admin_username";
                    MONGO_INITDB_ROOT_PASSWORD_FILE = "/run/secrets/jikan_db_admin_password";
                    MONGO_INITDB_DATABASE = "jikan_admin";
                  };
                  volumes = [
                    "${cfg.jikan.dataDir}/mongo:/data/db"
                    "${jikanMongoInit}:/docker-entrypoint-initdb.d/mongo-init.js:ro"
                    "${cfg.jikan.secrets.dbUsernameFile}:/run/secrets/jikan_db_username:ro"
                    "${cfg.jikan.secrets.dbPasswordFile}:/run/secrets/jikan_db_password:ro"
                    "${cfg.jikan.secrets.dbAdminUsernameFile}:/run/secrets/jikan_db_admin_username:ro"
                    "${cfg.jikan.secrets.dbAdminPasswordFile}:/run/secrets/jikan_db_admin_password:ro"
                  ];
                  extraOptions = [
                    "--network=${jikanNetwork}"
                    "--network-alias=jikan_mongo"
                  ];
                };

                jikan-redis = {
                  image = cfg.jikan.images.redis;
                  entrypoint = "/bin/sh";
                  cmd = [
                    "-c"
                    ''exec redis-server --requirepass "$(cat /run/secrets/jikan_redis_password)" --appendonly yes''
                  ];
                  volumes = [
                    "${cfg.jikan.dataDir}/redis:/data"
                    "${cfg.jikan.secrets.redisPasswordFile}:/run/secrets/jikan_redis_password:ro"
                  ];
                  extraOptions = [
                    "--network=${jikanNetwork}"
                    "--network-alias=jikan_redis"
                  ];
                };

                jikan-typesense = {
                  image = cfg.jikan.images.typesense;
                  entrypoint = "/bin/sh";
                  cmd = [
                    "-c"
                    ''TYPESENSE_API_KEY="$(cat /run/secrets/jikan_typesense_api_key)" exec /opt/typesense-server --data-dir /data''
                  ];
                  volumes = [
                    "${cfg.jikan.dataDir}/typesense:/data"
                    "${cfg.jikan.secrets.typesenseApiKeyFile}:/run/secrets/jikan_typesense_api_key:ro"
                  ];
                  extraOptions = [
                    "--network=${jikanNetwork}"
                    "--network-alias=jikan_typesense"
                  ];
                };

                jikan-rest = {
                  image = cfg.jikan.images.rest;
                  user = "10001:10001";
                  dependsOn = [ "jikan-mongo" "jikan-redis" "jikan-typesense" ];
                  ports = [ "127.0.0.1:${toString cfg.jikan.port}:8080" ];
                  environment = {
                    APP_DEBUG = "false";
                    LOG_LEVEL = "info";
                    APP_ENV = "production";
                    APP_URL = "http://127.0.0.1:8080";
                    CACHING = "true";
                    CACHE_DRIVER = "redis";
                    REDIS_HOST = "jikan_redis";
                    REDIS_PASSWORD__FILE = "/run/secrets/jikan_redis_password";
                    DB_CONNECTION = "mongodb";
                    DB_HOST = "jikan_mongo";
                    DB_DATABASE = "jikan";
                    DB_USERNAME__FILE = "/run/secrets/jikan_db_username";
                    DB_ADMIN__FILE = "/run/secrets/jikan_db_username";
                    DB_PASSWORD__FILE = "/run/secrets/jikan_db_password";
                    SCOUT_DRIVER = "typesense";
                    SCOUT_QUEUE = "false";
                    TYPESENSE_HOST = "jikan_typesense";
                    TYPESENSE_PORT = "8108";
                    TYPESENSE_API_KEY__FILE = "/run/secrets/jikan_typesense_api_key";
                    CORS_MIDDLEWARE = "true";
                    MICROCACHING = "true";
                    MICROCACHING_EXPIRE = "60";
                    MAX_RESULTS_PER_PAGE = toString cfg.jikan.maxResultsPerPage;
                  };
                  volumes = [
                    "${jikanRepositoryQuery}:/app/app/Support/RepositoryQuery.php:ro"
                    "${cfg.jikan.secrets.dbUsernameFile}:/run/secrets/jikan_db_username:ro"
                    "${cfg.jikan.secrets.dbPasswordFile}:/run/secrets/jikan_db_password:ro"
                    "${cfg.jikan.secrets.redisPasswordFile}:/run/secrets/jikan_redis_password:ro"
                    "${cfg.jikan.secrets.typesenseApiKeyFile}:/run/secrets/jikan_typesense_api_key:ro"
                  ];
                  extraOptions = [
                    "--network=${jikanNetwork}"
                    "--network-alias=jikan_rest"
                  ];
                };
              })
            ];

            systemd.services = lib.mkMerge [
              {
                aiometadata = {
                  description = "AIOMetadata Stremio metadata addon";
                  after = [ "network-online.target" ]
                    ++ lib.optional cfg.redis.createLocally "redis-aiometadata.service"
                    ++ lib.optional cfg.lumiereDb.createLocally "${ociBackend}-lumiere-db.service"
                    ++ lib.optional cfg.jikan.createLocally "${ociBackend}-jikan-rest.service";
                  wants = [ "network-online.target" ]
                    ++ lib.optional cfg.redis.createLocally "redis-aiometadata.service"
                    ++ lib.optional cfg.lumiereDb.createLocally "${ociBackend}-lumiere-db.service"
                    ++ lib.optional cfg.jikan.createLocally "${ociBackend}-jikan-rest.service";
                  wantedBy = [ "multi-user.target" ];

                  environment =
                    {
                      PORT = toString cfg.port;
                      AIOMETADATA_RUNTIME_DIR = cfg.dataDir;
                    }
                    // lib.optionalAttrs (cfg.hostName != null) { HOST_NAME = cfg.hostName; }
                    // lib.optionalAttrs (cfg.databaseUri != null) { DATABASE_URI = cfg.databaseUri; }
                    // lib.optionalAttrs (redisUrl != null) { REDIS_URL = redisUrl; }
                    // lib.optionalAttrs cfg.imageCache.enable { ENABLE_BUILTIN_POSTER_CACHE = "true"; }
                    // lib.optionalAttrs (cfg.imageCache.dir != null) { POSTER_CACHE_DIR = cfg.imageCache.dir; }
                    // lib.optionalAttrs (cfg.imageCache.maxSize != null) { POSTER_CACHE_MAX_SIZE = cfg.imageCache.maxSize; }
                    // lib.optionalAttrs (cfg.imageCache.memorySize != null) { POSTER_CACHE_MEMORY_SIZE = cfg.imageCache.memorySize; }
                    // lib.optionalAttrs (cfg.imageCache.ttlDays != null) { POSTER_CACHE_TTL_DAYS = toString cfg.imageCache.ttlDays; }
                    // lib.optionalAttrs (cfg.imageCache.inactiveDays != null) { POSTER_CACHE_INACTIVE_DAYS = toString cfg.imageCache.inactiveDays; }
                    // lib.optionalAttrs (cfg.imageCache.backgrounds != null) { POSTER_CACHE_BACKGROUNDS = lib.boolToString cfg.imageCache.backgrounds; }
                    // lib.optionalAttrs (cfg.imageCache.landscapePosters != null) { POSTER_CACHE_LANDSCAPE_POSTERS = lib.boolToString cfg.imageCache.landscapePosters; }
                    // lib.optionalAttrs (cfg.imageCache.logos != null) { POSTER_CACHE_LOGOS = lib.boolToString cfg.imageCache.logos; }
                    // lib.optionalAttrs (cfg.imageCache.thumbnails != null) { POSTER_CACHE_THUMBNAILS = lib.boolToString cfg.imageCache.thumbnails; }
                    // lib.optionalAttrs (cfg.imageCache.cast != null) { POSTER_CACHE_CAST = lib.boolToString cfg.imageCache.cast; }
                    // lib.optionalAttrs (cfg.imageCache.collections != null) { POSTER_CACHE_COLLECTIONS = lib.boolToString cfg.imageCache.collections; }
                    // lib.optionalAttrs (cfg.imageCache.processedImages != null) { POSTER_CACHE_PROCESSED_IMAGES = lib.boolToString cfg.imageCache.processedImages; }
                    // lib.optionalAttrs (cfg.imageCache.proxyPrefixUrl != null) { POSTER_PROXY_PREFIX_URL = cfg.imageCache.proxyPrefixUrl; }
                    // lib.optionalAttrs (cfg.imageCache.warmupUrl != null) { POSTER_WARMUP_URL = cfg.imageCache.warmupUrl; }
                    // lib.optionalAttrs (lumiereUrl != null) { LUMIERE_API_BASE = lumiereUrl; }
                    // lib.optionalAttrs (cfg.jikan.enable != null) { JIKAN_ENABLED = lib.boolToString cfg.jikan.enable; }
                    // lib.optionalAttrs (jikanUrl != null) { JIKAN_API_BASE = jikanUrl; }
                    // lib.optionalAttrs (cfg.jikan.pageSize != null) { MAL_PAGE_SIZE = toString cfg.jikan.pageSize; }
                    // lib.mapAttrs (_: toEnvValue) cfg.settings;

                  serviceConfig = {
                    Type = "simple";
                    User = cfg.user;
                    Group = cfg.group;
                    Restart = "on-failure";
                    RestartSec = "5s";
                    ExecStart =
                      if cfg.secretFiles == { }
                      then lib.getExe cfg.package
                      else "${startScript}";
                    EnvironmentFile = lib.mkIf (cfg.environmentFiles != [ ]) cfg.environmentFiles;
                    LoadCredential = lib.mkIf (cfg.secretFiles != { }) (
                      lib.mapAttrsToList (name: path: "${name}:${path}") cfg.secretFiles
                    );
                    StateDirectory = lib.mkIf (cfg.dataDir == "/var/lib/aiometadata") "aiometadata";
                    ReadWritePaths = lib.mkIf (readWritePaths != [ ]) readWritePaths;

                    # Hardening (MemoryDenyWriteExecute is intentionally omitted for Node.js/V8 JIT)
                    NoNewPrivileges = true;
                    PrivateTmp = true;
                    PrivateDevices = true;
                    ProtectSystem = "strict";
                    ProtectHome = true;
                    ProtectKernelTunables = true;
                    ProtectKernelModules = true;
                    ProtectControlGroups = true;
                  };
                };
              }

              (lib.mkIf cfg.jikan.createLocally (
                let
                  jikanNetDep = {
                    after = [ "aiometadata-jikan-network.service" ];
                    requires = [ "aiometadata-jikan-network.service" ];
                  };
                in
                {
                  aiometadata-jikan-network = {
                    description = "Create container network for AIOMetadata self-hosted Jikan";
                    after = [ "network.target" ] ++ lib.optional (ociBackend == "docker") "docker.service";
                    requires = lib.optional (ociBackend == "docker") "docker.service";
                    wantedBy = [ "multi-user.target" ];
                    serviceConfig = {
                      Type = "oneshot";
                      RemainAfterExit = true;
                      ExecStart = pkgs.writeShellScript "aiometadata-jikan-network" ''
                        set -euo pipefail
                        ${ociBin} network inspect ${jikanNetwork} >/dev/null 2>&1 \
                          || ${ociBin} network create ${jikanNetwork}
                      '';
                    };
                  };

                  "${ociBackend}-jikan-mongo" = jikanNetDep;
                  "${ociBackend}-jikan-redis" = jikanNetDep;
                  "${ociBackend}-jikan-typesense" = jikanNetDep;
                  "${ociBackend}-jikan-rest" = jikanNetDep;
                }
              ))
            ];
          };
        };
    in
    perSystem // {
      nixosModules = {
        aiometadata = nixosModule;
        default = nixosModule;
      };
    };
}
