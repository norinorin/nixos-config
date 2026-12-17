{
  den,
  inputs,
  ...
}: {
  flake-file.inputs = {
    smooth-scroll = {
      url = "github:thomasschafer/smooth-scroll.hx";
      flake = false;
    };

    helix-discord-rpc = {
      url = "github:norinorin/helix-discord-rpc";
      inputs.nixpkgs.follows = "nixpkgs-rolling";
    };
  };

  den.aspects.helix = {
    includes = [
      den.aspects.theme
    ];

    homeManager = {
      pkgs,
      config,
      lib,
      ...
    }: let
      helix-discord-rpc = inputs.helix-discord-rpc.packages.${pkgs.stdenv.hostPlatform.system}.default;
    in {
      xdg.configFile."helix/themes/stylix-min.toml".source = let
        toml = pkgs.formats.toml {};
        semanticBold = [
          "tag"
        ];

        semanticNormal = [
          "variable"
          "label"
          "namespace"
        ];

        theme = let
          mkScope = value: names:
            builtins.listToAttrs (map (name: {
                inherit name value;
              })
              names);
        in
          {
            inherits = "stylix";
          }
          // mkScope {
            fg = "base05";
            modifiers = ["bold"];
          }
          semanticBold
          // mkScope "base05"
          semanticNormal;
      in
        toml.generate "stylix-min" theme;

      programs.helix = {
        enable = true;
        package = pkgs.steelix.override {
          helix-unwrapped = pkgs.helix-unwrapped.overrideAttrs (old: {
            postPatch =
              (old.postPatch or "")
              + ''
                patch -p1 < ${./multi-set-option.patch}
              '';
          });
        };

        settings = {
          theme = lib.mkForce "stylix-min";
          editor = {
            cursor-shape = {
              normal = "block";
              insert = "bar";
              select = "underline";
            };
            file-picker = {
              hidden = true;
              git-ignore = true;
            };
          };
          keys.normal = {
            C-j = ":half-page-down-smooth";
            C-k = ":half-page-up-smooth";
            pageup = ":page-up-smooth";
            pagedown = ":page-down-smooth";
            C-t = ":sh $TERMINAL"; # $TERMINAL is set in users/<user>.nix
            C-g = [
              ":write-all"
              ":insert-output lazygit >/dev/tty"
              ":redraw"
              ":reload-all"
            ];
            C-h = [
              ":toggle file-picker.hidden"
              ":toggle file-picker.git-ignore"
            ];
            space.e = [
              ":sh rm -f /tmp/unique-file-h21a434"
              ":insert-output ${pkgs.yazi}/bin/yazi \"%{buffer_name}\" --chooser-file=/tmp/unique-file-h21a434"
              ":sh printf \"\x1b[?1049h\x1b[?2004h\" > /dev/tty"
              ":open %sh{cat /tmp/unique-file-h21a434}"
              ":redraw"
            ];
          };
        };

        languages = {
          language-server = {
            # these commands will be available via nix shell
            rust-analyzer = {
              command = "rust-analyzer";
              config = {
                check = {command = "clippy";};
                cargo = {sysroot = "discover";};
              };
            };
            nil = {
              command = lib.getExe pkgs.nil;
              config = {
                nil.formatting.command = [(lib.getExe pkgs.alejandra)];
              };
            };
            basedpyright = {
              command = "${pkgs.basedpyright}/bin/basedpyright-langserver";
              args = ["--stdio"];
              config = {
                basedpyright.analysis = {
                  typeCheckingMode = "standard";
                  diagnosticMode = "workspace";
                  diagnosticSeverityOverrides = {
                    reportMissingImports = "error";
                    reportUnknownMemberType = "warning";
                    reportUnknownArgumentType = "warning";
                    reportUnknownVariableType = "warning";
                    reportUnknownParameterType = "warning";
                    reportAny = "none";
                    reportExplicitAny = "none";
                    reportUnnecessaryTypeIgnoreComment = "warning";
                    reportIgnoreCommentWithoutRule = "warning";
                  };
                };
              };
            };
            ruff = {
              command = lib.getExe pkgs.ruff;
              args = ["server"];
              config.settings = {
                configurationPreference = "filesystemFirst";
                lineLength = 100;
                lint = {
                  select = [
                    "E" # pycodestyle errors
                    "F" # pyflakes
                    "W" # pycodestyle warnings
                    "I" # import sorting
                    "UP" # python version upgrades
                    "B" # bugbear checks
                    "SIM" # code simplification
                    "RUF" # ruff-specific rules
                    "ASYNC" # async-related checks
                    "S" # security checks
                    "PIE" # flake8-pie improvements
                    "PERF" # performance checks
                    "FURB" # refurb modernization checks
                  ];
                  ignore = [
                    "E501" # line too long
                    "S101" # assert statements
                    "RUF001" # ambiguous unicode in strings
                    "RUF002" # ambiguous unicode in docstrings
                    "RUF003" # ambiguous unicode in comments
                  ];
                  perFileIgnores = {
                    "**/__init__.py" = ["F401"]; # allow unused imports for package exports
                  };
                };
                format = {
                  quoteStyle = "double";
                  indentStyle = "space";
                  lineEnding = "lf";
                  skipMagicTrailingComma = false;
                };
              };
            };
            mpls = {
              command = "${pkgs.mpls}/bin/mpls";
            };
            marksman = {
              command = "${pkgs.marksman}/bin/marksman";
            };
            scheme-langserver = {
              command = "${pkgs.akkuPackages.scheme-langserver}/bin/scheme-langserver";
            };
            typescript-language-server = {
              command = "${pkgs.typescript-language-server}/bin/typescript-language-server";
              args = ["--stdio"];
            };
            eslint = {
              command = "${pkgs.vscode-langservers-extracted}/bin/vscode-eslint-language-server";
              args = ["--stdio"];
            };
            deno = {
              command = "${pkgs.deno}/bin/deno";
              args = ["lsp"];
            };
            vscode-json-language-server = {
              command = "${pkgs.vscode-langservers-extracted}/bin/vscode-json-language-server";
            };
            vscode-html-language-server = {
              command = "${pkgs.vscode-langservers-extracted}/bin/vscode-html-language-server";
            };
            vscode-css-language-server = {
              command = "${pkgs.vscode-langservers-extracted}/bin/vscode-css-language-server";
            };
            tombi = {
              command = "${pkgs.tombi}/bin/tombi";
            };
            qmlls = {
              command = "${pkgs.kdePackages.qtdeclarative}/bin/qmlls";
            };
            air = {
              command = lib.getExe pkgs.air;
              args = ["language-server"];
            };
            tailwindcss-ls = {
              command = lib.getExe pkgs.tailwindcss-language-server;
              args = ["--stdio"];
            };
          };

          language = [
            {
              name = "python";
              auto-format = true;
              # list ruff first, see: https://github.com/helix-editor/helix/pull/14481#issuecomment-4866124296
              language-servers = ["ruff" "basedpyright"];
              code-actions-on-save = ["source.organizeImports" "source.fixAll"];
            }
            {
              name = "rust";
              auto-format = true;
              language-servers = ["rust-analyzer"];
            }
            {
              name = "nix";
              auto-format = true;
              language-servers = ["nil"];
              formatter = {
                command = lib.getExe pkgs.alejandra;
              };
            }
            {
              name = "markdown";
              auto-format = true;
              language-servers = ["marksman" "mpls"];
              formatter = {
                command = lib.getExe pkgs.dprint;
                args = ["fmt" "--stdin" "markdown"];
              };
              soft-wrap.enable = true;
            }
            {
              name = "scheme";
              auto-format = true;
              language-servers = ["scheme-langserver"];
              formatter = {
                command = lib.getExe pkgs.schemat;
              };
              file-types = ["scm" "ss" "lisp" "rkt"];
            }
            {
              name = "typescript";
              auto-format = true;
              language-servers = ["typescript-language-server" "eslint"];
              formatter = {
                command = lib.getExe pkgs.dprint;
                args = ["fmt" "--stdin" "ts"];
              };
            }
            {
              name = "javascript";
              auto-format = true;
              language-servers = ["typescript-language-server" "eslint"];
              formatter = {
                command = lib.getExe pkgs.dprint;
                args = ["fmt" "--stdin" "js"];
              };
            }
            {
              name = "jsx";
              auto-format = true;
              language-servers = ["typescript-language-server" "eslint" "tailwindcss-ls"];
              formatter = {
                command = lib.getExe pkgs.dprint;
                args = ["fmt" "--stdin" "jsx"];
              };
            }
            {
              name = "tsx";
              auto-format = true;
              language-servers = ["deno" "eslint" "tailwindcss-ls"];
              formatter = {
                command = lib.getExe pkgs.dprint;
                args = ["fmt" "--stdin" "tsx"];
              };
            }
            {
              name = "json";
              auto-format = true;
              language-servers = ["vscode-json-language-server"];
              formatter = {
                command = lib.getExe pkgs.dprint;
                args = ["fmt" "--stdin" "json"];
              };
              file-types = ["json" "jsonl"];
              soft-wrap.enable = true;
            }
            {
              name = "html";
              auto-format = true;
              language-servers = ["vscode-html-language-server" "tailwindcss-ls"];
              formatter = {
                command = lib.getExe pkgs.prettier;
                args = ["--parser" "html"];
              };
              soft-wrap.enable = true;
            }
            {
              name = "css";
              auto-format = true;
              language-servers = ["tailwindcss-ls" "vscode-css-language-server"];
              formatter = {
                command = lib.getExe pkgs.prettier;
                args = ["--parser" "css"];
              };
            }
            {
              name = "toml";
              auto-format = true;
              language-servers = ["tombi"];
              soft-wrap.enable = true;
            }
            {
              name = "r";
              language-servers = ["air" "r"];
              auto-format = true;
            }
          ];
        };
      };

      # helix plugins
      xdg.configFile."helix/plugins/smooth-scroll.hx".source = inputs.smooth-scroll;
      xdg.configFile."helix/plugins/helix-discord-rpc".source = "${helix-discord-rpc}/share/helix-discord-rpc";
      xdg.configFile."helix/init.scm".text = ''
        (require "plugins/smooth-scroll.hx/smooth-scroll.scm")
        (require "plugins/helix-discord-rpc/init.scm")
        (require "plugins/helix-discord-rpc/utils.scm")

        (discord-rpc-register-details-fn
          (lambda ()
            "In a workspace"))
        (discord-rpc-set-reset-mode "never")
        (discord-rpc-connect)
      '';
      home.file = {
        ".steel/native/libhelix_discord_rpc.so".source = "${helix-discord-rpc}/lib/libhelix_discord_rpc.so";
      };
    };
  };
}
