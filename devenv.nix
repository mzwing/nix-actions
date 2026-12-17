{pkgs, ...}: {
  languages.nix.enable = true;

  languages.shell.enable = true;

  languages.python = {
    enable = true;
    lsp.package = pkgs.ty;
  };

  packages = with pkgs; [
    act
    actionlint
    alejandra
    just
    ruff
    yamllint
    yq-go
  ];

  files = let
    mcpServers.devenv = {
      command = "devenv";
      args = ["mcp"];
    };
  in {
    ".mcp.json".json = {inherit mcpServers;};
    ".agents/plugins/devenv/plugin.json".json.name = "devenv";
    ".agents/plugins/devenv/mcp_config.json".json = {inherit mcpServers;};
  };

  enterTest = ''
    act --version
    actionlint -version
    alejandra --version
    bash-language-server --version
    just --version
    nixd --version
    python --version
    ruff --version
    shellcheck --version
    shfmt --version
    ty --version
    yamllint --version
    yq --version
  '';
}
