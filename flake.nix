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

          # Skip configurePhase because `configure/` is a frontend directory
          dontConfigure = true;

          # Only feed lockfiles into fetchNpmDeps so unrelated source edits don't invalidate it
          npmDeps = pkgs.fetchNpmDeps {
            src = pkgs.lib.fileset.toSource {
              root = ./.;
              fileset = pkgs.lib.fileset.unions [
                ./package.json
                ./package-lock.json
              ];
            };
            hash = "sha256-JsAD51DnM1t2RcqXSYys77FIDwfGFE7go67/Mmolec8=";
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
          toEnvValue = v:
            if builtins.isBool v then lib.boolToString v
            else toString v;
          redisUrl =
            if cfg.redis.url != null then cfg.redis.url
            else if cfg.redis.createLocally then "redis://127.0.0.1:${toString cfg.redis.port}"
            else null;
          startScript = pkgs.writeShellScript "aiometadata-start" ''
            set -euo pipefail
            ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: _: ''
              export ${name}="$(< "$CREDENTIALS_DIRECTORY/${name}")"
            '') cfg.secretFiles)}
            exec ${lib.getExe cfg.package}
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

            settings = lib.mkOption {
              type = lib.types.attrsOf (lib.types.oneOf [ lib.types.str lib.types.int lib.types.bool ]);
              default = { };
              example = {
                LOG_LEVEL = "info";
                ENABLE_BUILTIN_POSTER_CACHE = true;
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
              example = lib.literalExpression ''
                [ config.sops.templates."aiometadata.env".path ]
              '';
              description = ''
                List of paths to systemd `EnvironmentFile` files containing `KEY=VALUE` pairs
                (for example from `sops.templates` or `sops.secrets`).
                Read by systemd as root before dropping privileges, so files may remain `root:root` `0400`.
              '';
            };

            secretFiles = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              example = lib.literalExpression ''
                {
                  BUILT_IN_TMDB_API_KEY = config.sops.secrets."aiometadata/tmdb_api_key".path;
                  BUILT_IN_TVDB_API_KEY = config.sops.secrets."aiometadata/tvdb_api_key".path;
                  ADMIN_KEY = config.sops.secrets."aiometadata/admin_key".path;
                }
              '';
              description = ''
                Attribute set mapping environment variable names to runtime secret file paths
                (such as `config.sops.secrets.<name>.path` or `config.age.secrets.<name>.path`).
                Loaded via systemd `LoadCredential` so secret files can stay `root:root` `0400`
                and never enter `/nix/store`.
              '';
            };
          };

          config = lib.mkIf cfg.enable {
            assertions = lib.mapAttrsToList (name: _: {
              assertion = builtins.match "^[A-Za-z_][A-Za-z0-9_]*$" name != null;
              message = "services.aiometadata.secretFiles: '${name}' is not a valid environment variable name.";
            }) cfg.secretFiles;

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

            systemd.tmpfiles.rules = lib.mkIf (cfg.dataDir != "/var/lib/aiometadata") [
              "d '${cfg.dataDir}' 0750 ${cfg.user} ${cfg.group} -"
            ];

            systemd.services.aiometadata = {
              description = "AIOMetadata Stremio metadata addon";
              after = [ "network-online.target" ]
                ++ lib.optional cfg.redis.createLocally "redis-aiometadata.service";
              wants = [ "network-online.target" ]
                ++ lib.optional cfg.redis.createLocally "redis-aiometadata.service";
              wantedBy = [ "multi-user.target" ];

              environment =
                {
                  PORT = toString cfg.port;
                  AIOMETADATA_RUNTIME_DIR = cfg.dataDir;
                }
                // lib.optionalAttrs (cfg.hostName != null) { HOST_NAME = cfg.hostName; }
                // lib.optionalAttrs (cfg.databaseUri != null) { DATABASE_URI = cfg.databaseUri; }
                // lib.optionalAttrs (redisUrl != null) { REDIS_URL = redisUrl; }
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
                ReadWritePaths = lib.mkIf (cfg.dataDir != "/var/lib/aiometadata") [ cfg.dataDir ];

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
