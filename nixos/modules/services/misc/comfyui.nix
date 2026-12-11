{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.comfyui;

  # By default a StateDirectory is used; anything else needs its own directory and a hole in the unit's mount namespace.
  isDefaultDataDir = cfg.dataDir == "/var/lib/comfyui";

  # Resolve custom node dependencies against the final ComfyUI Python set.
  # This keeps e.g. torch and cudaPackages consistent with the server rather
  # than pulling a second copy from a separate `python3Packages` instance.
  package = cfg.package.override (oldArgs: {
    extraPackages =
      ps:
      lib.unique (
        (oldArgs.extraPackages or (_: [ ])) ps
        ++ cfg.extraPackages ps
        ++ lib.concatMap (node: (node.passthru.comfyui.pythonDeps or (_: [ ])) ps) cfg.customNodes
      );
  });

  modelDrvs = map (m: {
    inherit m;
    drv = pkgs.fetchurl {
      inherit (m) url hash;
      # `fetchurl` uses `name` for its store path. Strip any directory prefix
      # so the store entry stays a clean basename.
      name = baseNameOf m.name;
    };
  }) cfg.models;

  customNodeName = node: node.passthru.comfyui.installName or node.pname;

  customNodeNames = map customNodeName cfg.customNodes;

  # Shared tree for declarative extra paths. Models and custom node packages
  # are exposed as subdirectories of the same read-only store tree.
  extraPathsTree = pkgs.linkFarm "comfyui-extra-paths" (
    (lib.concatMap (
      x:
      map (p: {
        name = "models/${p}/${x.m.name}";
        path = x.drv;
      }) x.m.installPaths
    ) modelDrvs)
    ++ map (node: {
      name = "custom_nodes/${customNodeName node}";
      path = node;
    }) cfg.customNodes
  );

  modelPaths = lib.unique (lib.concatMap (m: m.installPaths) cfg.models);

  # Extra paths are passed to ComfyUI with --extra-model-paths-config.
  # `is_default = true` makes ComfyUI search the model tree before
  # dataDir/models, so declarative models win over same-named manual files.
  extraPathsConfig = pkgs.writeText "comfyui-extra-paths.yaml" (
    builtins.toJSON (
      lib.optionalAttrs (cfg.models != [ ]) {
        "nix-models" = {
          base_path = "${extraPathsTree}";
          is_default = true;
        }
        // lib.listToAttrs (
          map (path: {
            name = path;
            value = "models/${path}";
          }) modelPaths
        );
      }
      // lib.optionalAttrs (cfg.customNodes != [ ]) {
        "nix-custom-nodes" = {
          base_path = "${extraPathsTree}";
          custom_nodes = "custom_nodes";
        };
      }
    )
  );
in
{
  options = {
    services.comfyui = {
      enable = lib.mkEnableOption "ComfyUI";
      package = lib.mkPackageOption pkgs "comfyui" { };

      dataDir = lib.mkOption {
        type = lib.types.path;
        default = "/var/lib/comfyui";
        example = "/srv/comfyui";
        description = ''
          Directory holding ComfyUI's state: models, custom nodes, inputs, outputs and the database.

          Defaults to the unit's `StateDirectory`.
          Any other directory is created with systemd-tmpfiles and bind-mounted into the service.

          Existing state is not migrated, you need to move it yourself.
        '';
      };

      finalPackage = lib.mkOption {
        type = lib.types.package;
        internal = true;
        readOnly = true;
        default = package;
        description = "The final ComfyUI package which is being used in the service.";
      };

      listen = lib.mkOption {
        type = with lib.types; listOf str;
        default = [
          "127.0.0.1"
          "::1"
        ];
        example = [
          "0.0.0.0"
          "::"
        ];
        description = ''
          The host addresses on which ComfyUI should listen.
        '';
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8188;
        example = 1234;
        description = ''
          The port on that ComfyUI will listen.
        '';
      };

      extraArgs = lib.mkOption {
        type = with lib.types; listOf str;
        default = [ ];
        example = [
          "--enable-assets"
          "--preview-method=auto"
        ];
        description = ''
          Extra arguments to pass to the server. See `comfyui --help` for available args.

          Flags set by the module are prepended with `lib.mkBefore`, so any user supplied flag wins over that.
        '';
      };

      models = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              name = lib.mkOption {
                type = lib.types.str;
                description = ''
                  The model file name, relative to `models/<installPath>` in the declarative model tree.
                  It may contain subdirectories, for example
                  `"Comfy-Org/Qwen-Image-2.1/qwen_image_2.1_vae_bf16.safetensors"`.
                  It must be unique within the same `<installPath>`, to avoid conflicts.
                '';
              };
              url = lib.mkOption {
                type = lib.types.str;
                description = ''
                  The download URL of the model file.
                  Pinned-resolve URLs (e.g. HuggingFace's `/resolve/<commit>/<file>`) are recommended to have a stable hash.
                '';
              };
              hash = lib.mkOption {
                type = lib.types.str;
                example = lib.fakeHash;
                description = ''
                  The SRI hash of the model file. Generate it with `nix store prefetch-file <url>`,
                  or convert the output of `nix-prefetch-url <url>` with
                  `nix hash convert --hash-algo sha256 --to sri <hash>`.

                  Alternatively, set this to `lib.fakeHash`, build once and copy the hash from the error message.
                '';
              };
              installPaths = lib.mkOption {
                # A directory string is converted to a list.
                type =
                  with lib.types;
                  coercedTo (strMatching "[A-Za-z0-9_-]+") lib.singleton (
                    nonEmptyListOf (strMatching "[A-Za-z0-9_-]+")
                  );
                description = ''
                  String or list of target subdirectory names below `models/`, such as `upscale_models`, `loras`, `checkpoints`.
                  Write bare directory names (the module assembles them into `models/<installPath>`
                  in the declarative model tree); a single string is also accepted and upgraded to a one-element list.
                  The names `base_path` and `is_default` are reserved by the extra-model-paths format.
                '';
                example = [ "upscale_models" ];
              };
            };
          }
        );
        default = [ ];
        example = lib.literalExpression ''
          [ {
            name = "RealESRGAN_x4plus_anime_6B.pth";
            url = "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.2.4/RealESRGAN_x4plus_anime_6B.pth";
            hash = "sha256-+HLYN9PJDtLgUie+1xGvVnGm/RyffX6RyRGmHxVemdo=";
            installPaths = "upscale_models";
          } ]
        '';
        description = ''
          ComfyUI models to fetch and expose through a read-only model tree.
          The tree is passed to ComfyUI with `--extra-model-paths-config`, and declarative
          models take precedence over files with the same name in `''${services.comfyui.dataDir}/models`.
          Files placed manually in the `models` directory are left untouched and remain
          available as a fallback.
        '';
      };

      customNodes = lib.mkOption {
        type = lib.types.listOf (
          lib.types.addCheck lib.types.package (p: p.passthru.comfyui.isCustomNode or false)
          // {
            name = "comfyui-custom-node";
            description = "package with passthru.comfyui.isCustomNode = true";
          }
        );
        default = [ ];
        example = lib.literalExpression ''
          with pkgs.comfyui-custom-nodes; [ comfyui-crystools ]
        '';
        description = ''
          ComfyUI custom node packages to expose through the read-only extra-paths tree.

          Each package is expected to provide `passthru.comfyui.isCustomNode = true` and a source tree at its output root.
          The optional `passthru.comfyui.installName` controls the directory name below `custom_nodes` in the
          extra-paths tree; it defaults to the package's `pname`.
          Python dependencies declared through `passthru.comfyui.pythonDeps` are added to ComfyUI's Python environment.

          Manually installed custom nodes in `''${services.comfyui.dataDir}/custom_nodes` are left untouched.
          The declarative `custom_nodes` path is scanned after the manual directory, so nodes with the same name loaded from it take precedence.
        '';
      };

      extraPackages = lib.mkOption {
        type = lib.types.functionTo (lib.types.listOf lib.types.package);
        default = _: [ ];
        defaultText = lib.literalExpression "ps: with ps; [ ]";
        example = lib.literalExpression ''
          ps: with ps; [ comfyui-manager ]
        '';
        description = ''
          List of packages to add to ComfyUI's Python environment.

          A popular example is `python3Packages.comfyui-manager` for installing and managing custom nodes from within ComfyUI.
          Add `--enable-manager` to `services.comfyui.extraArgs` to load it.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (path: path != "base_path" && path != "is_default") modelPaths;
        message = "services.comfyui.models: installPaths must not use the reserved names `base_path` or `is_default`.";
      }
      {
        assertion = lib.all (
          name: builtins.match "[A-Za-z0-9._-]+" name != null && name != "." && name != ".."
        ) customNodeNames;
        message = "services.comfyui.customNodes: installName must be a single path component matching [A-Za-z0-9._-]+.";
      }
      {
        assertion = lib.allUnique customNodeNames;
        message = "services.comfyui.customNodes: installName values must be unique.";
      }
    ];

    services.comfyui.extraArgs = lib.mkBefore (
      [
        "--base-directory=${cfg.dataDir}"
        "--database-url=sqlite:///${cfg.dataDir}/user/comfyui.db"
        "--listen=${lib.concatStringsSep "," cfg.listen}"
        "--port=${toString cfg.port}"
      ]
      ++ lib.optional (
        cfg.models != [ ] || cfg.customNodes != [ ]
      ) "--extra-model-paths-config=${extraPathsConfig}"
    );

    # owner read back from the unit, not spelled out: StateDirectory= infers it, this rule has to be told
    systemd.tmpfiles.settings = lib.mkIf (!isDefaultDataDir) {
      "10-comfyui".${cfg.dataDir}.d = {
        user = config.systemd.services.comfyui.serviceConfig.User;
        group = config.systemd.services.comfyui.serviceConfig.Group;
        mode = "0700";
      };
    };

    systemd.services.comfyui = {
      description = "Powerful and modular diffusion model GUI, api and backend";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];

      preStart = ''
        for d in custom_nodes input output models; do
          if [[ ! -d "${cfg.dataDir}/$d" ]]; then
            cp --no-preserve=all -r ${cfg.finalPackage}/share/comfyui/$d "${cfg.dataDir}/"
          fi
        done

        # Remove stale symlinks from the previous model implementation.
        # Declarative models now live in the read-only extra-paths tree.
        readarray -d "" stale < <(find "${cfg.dataDir}/models" -type l -print0)
        for link in "''${stale[@]}"; do
          if [[ "$(readlink "$link")" == ${lib.escapeShellArg builtins.storeDir}/* ]]; then
            rm "$link"
          fi
        done
      '';

      serviceConfig = {
        ExecStart = "${lib.getExe cfg.finalPackage} ${lib.escapeShellArgs cfg.extraArgs}";
        Group = "comfyui";
        Restart = "always";
        RestartSec = "5sec"; # don't crash loop immediately
        StateDirectory = lib.mkIf isDefaultDataDir "comfyui";
        Type = "simple";
        User = "comfyui";

        # This is a bind mount, not ReadWritePaths, so that with ProtectHome it is not shadowed by a tmpfs.
        BindPaths = lib.mkIf (!isDefaultDataDir) [ cfg.dataDir ];

        # required for Torch and GPU acceleration
        BindReadOnlyPaths = [ "/proc/cpuinfo" ];
        PrivateDevices = false;
        ProcSubset = "all";

        CapabilityBoundingSet = [ "" ];
        DeviceAllow = null;
        LockPersonality = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateUsers = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = "tmpfs";
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProtectSystem = "strict";
        RemoveIPC = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        RuntimeDirectoryMode = "700";
        StateDirectoryMode = "700";
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
        ];
      };
    };

    users = {
      groups.comfyui = { };
      users.comfyui = {
        group = "comfyui";
        home = cfg.dataDir;
        isSystemUser = true;
      };
    };
  };

  meta.maintainers = pkgs.comfyui.meta.maintainers;
}
