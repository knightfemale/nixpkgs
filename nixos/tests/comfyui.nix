{
  pkgs,
  ...
}:

{
  name = "comfyui";
  meta.maintainers = pkgs.comfyui.meta.maintainers;

  nodes.machine = {
    services.comfyui = {
      enable = true;
      extraArgs = [ "--cpu" ];
      customNodes = [ pkgs.comfyui-custom-nodes.comfyui-crystools ];
    };

    virtualisation = {
      cores = 2;
      # ComfyUI imports torch even with --cpu; 512 MiB is too small.
      memorySize = 4096;
    };
  };

  testScript = ''
    start_all()
    machine.wait_for_unit("comfyui.service")
    machine.wait_for_open_port(8188)

    # Restart before asserting behavior, so both first-start and restart paths
    # have to work.
    machine.succeed("mkdir -p /var/lib/comfyui/custom_nodes/Manual")
    machine.succeed("echo 'NODE_CLASS_MAPPINGS = { }' > /var/lib/comfyui/custom_nodes/Manual/__init__.py")
    machine.systemctl("restart", "comfyui")
    machine.wait_for_unit("comfyui.service")
    machine.wait_for_open_port(8188)
    machine.succeed("test -f /var/lib/comfyui/custom_nodes/Manual/__init__.py")

    # Crystools is a real node with dependencies outside ComfyUI's
    # appDependencies.  Seeing it in object_info proves both custom-node
    # discovery and pythonDeps merging.
    machine.wait_until_succeeds(
      "${pkgs.curl}/bin/curl -fsS http://127.0.0.1:8188/object_info | ${pkgs.gnugrep}/bin/grep -q 'Crystools'"
    )

    # The extension assets are served under the capitalized installName, and
    # the CSS uses the selector for the current action bar.
    machine.succeed(
      "${pkgs.curl}/bin/curl -fsS http://127.0.0.1:8188/extensions/ComfyUI-Crystools/styles.js | ${pkgs.gnugrep}/bin/grep -q 'extensions/ComfyUI-Crystools/monitor.css'"
    )
    machine.succeed(
      "${pkgs.curl}/bin/curl -fsS http://127.0.0.1:8188/extensions/ComfyUI-Crystools/monitor.css | ${pkgs.gnugrep}/bin/grep -q '^#crystools-monitors-root {'"
    )
  '';
}
