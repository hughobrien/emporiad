{
  description = "emporiad — Prometheus exporter for Emporia Vue energy monitors";

  inputs = {
    ci.url = "git+https://forgejo.wg/hughobrien/ci.git?ref=main";
    nixpkgs.follows = "ci/nixpkgs";
  };

  outputs =
    {
      self,
      ci,
      nixpkgs,
    }:
    let
      forEachSystem = nixpkgs.lib.genAttrs ci.lib.systems;
      version = "0.1.0";

      mkPackage =
        pkgs:
        pkgs.buildGo127Module {
          pname = "emporiad";
          inherit version;
          src = ./.;
          # When go.mod/go.sum change, set this to pkgs.lib.fakeHash, build, and
          # paste the `got:` hash.
          vendorHash = "sha256-MP1q99k5Vpi89ZYgDxcxzeL6KvOyNsIdwA7GEHgsGYA=";
          subPackages = [ "cmd/emporiad" ];
          ldflags = [
            "-s"
            "-w"
            "-X main.version=${version}"
          ];
          doCheck = true;
          meta = with pkgs.lib; {
            description = "Prometheus exporter for Emporia Vue energy monitors";
            license = licenses.gpl3Plus;
            platforms = platforms.unix;
            mainProgram = "emporiad";
          };
        };

      moduleSystem =
        extra:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            self.nixosModules.default
            {
              boot.isContainer = true;
              system.stateVersion = "26.05";
              networking.hostName = "my-host";
              services.emporiad = {
                enable = true;
                credentialsFile = "/run/emporia";
                prometheus.enable = true;
                push.offsite.url = "http://offsite:8428";
              };
            }
            extra
          ];
        };

      # Evaluation fails (so the check does) if the options stop doing their job.
      moduleCheck =
        let
          vm = (moduleSystem { services.victoriametrics.enable = true; }).config;
          prom =
            (moduleSystem {
              services.prometheus = {
                enable = true;
                extraFlags = [ "--web.enable-remote-write-receiver" ];
              };
            }).config;
          vmWildcardV4 =
            (moduleSystem {
              services.victoriametrics = {
                enable = true;
                listenAddress = "0.0.0.0:8428";
              };
            }).config;
          vmWildcardV6 =
            (moduleSystem {
              services.victoriametrics = {
                enable = true;
                listenAddress = "[::]:8428";
              };
            }).config;
          promV6 =
            (moduleSystem {
              services.prometheus = {
                enable = true;
                listenAddress = "::1";
                extraFlags = [ "--web.enable-remote-write-receiver" ];
              };
            }).config;
          promWildcardV6 =
            (moduleSystem {
              services.prometheus = {
                enable = true;
                listenAddress = "::";
                extraFlags = [ "--web.enable-remote-write-receiver" ];
              };
            }).config;
          inherit (nixpkgs) lib;
          exec = c: c.systemd.services.emporiad.serviceConfig.ExecStart;
          failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
          clash =
            (moduleSystem {
              services.victoriametrics.enable = true;
              services.emporiad.push.my_host.url = "http://elsewhere:8428";
            }).config;
          withPct =
            (moduleSystem {
              services.victoriametrics.enable = true;
              services.emporiad.push.pct.url = "http://h/a%b$c";
            }).config;
          nostore = (moduleSystem { }).config;
          withStation =
            (moduleSystem {
              services.victoriametrics.enable = true;
              services.emporiad.ambientStation = "00:11:22:AA:BB:CC";
            }).config;
          job = jobs: lib.findFirst (j: j.job_name == "emporiad") null jobs;
          drops =
            j:
            lib.any (
              r: r.source_labels == [ "pushed_my_host" ] && r.regex == "true" && r.action == "drop"
            ) j.metric_relabel_configs;
        in
        assert vm.systemd.services.emporiad.serviceConfig.LoadCredential == [ "credentials:/run/emporia" ];
        assert lib.hasInfix "\"--push\" \"my_host=http://127.0.0.1:8428\"" (exec vm);
        assert lib.hasInfix "\"--push\" \"offsite=http://offsite:8428\"" (exec vm);
        # systemd's own quoting: %d stays for systemd to expand, a literal % or $ is doubled.
        assert lib.hasInfix "\"--credentials\" %d/credentials \"--poll-interval\"" (exec vm);
        assert lib.hasInfix "\"--push\" \"pct=http://h/a%%b$$c\"" (exec withPct);
        assert failed vm == [ ];
        assert !(lib.hasInfix "--ambient-mac" (exec vm));
        assert lib.hasInfix "\"--ambient-mac\" \"00:11:22:AA:BB:CC\"" (exec withStation);
        assert lib.any (lib.hasInfix "also names the local store") (failed clash);
        assert lib.any (lib.hasInfix "no local metrics store") nostore.warnings;
        assert !(lib.any (lib.hasInfix "no local metrics store") vm.warnings);
        assert drops (job vm.services.victoriametrics.prometheusConfig.scrape_configs);
        assert vm.services.prometheus.scrapeConfigs == [ ];
        assert lib.hasInfix "\"--push\" \"my_host=http://127.0.0.1:9090\"" (exec prom);
        assert drops (job prom.services.prometheus.scrapeConfigs);
        assert lib.hasInfix "\"--push\" \"my_host=http://127.0.0.1:8428\"" (exec vmWildcardV4);
        assert lib.hasInfix "\"--push\" \"my_host=http://[::1]:8428\"" (exec vmWildcardV6);
        assert lib.hasInfix "\"--push\" \"my_host=http://[::1]:9090\"" (exec promV6);
        assert lib.hasInfix "\"--push\" \"my_host=http://[::1]:9090\"" (exec promWildcardV6);
        vm.systemd.units."emporiad.service".unit;

      defaultModule =
        { pkgs, lib, ... }:
        {
          imports = [ ./nix/module.nix ];
          services.emporiad.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        };
    in
    ci.lib.repo {
      inherit self;
      lintArgs.markdownExclude = [ "docs/superpowers" ];
      packages =
        p:
        [
          p.go_1_27
          p.gopls
          p.gotools
        ]
        # clang on Darwin shadows Xcode clang; only the Linux -race check needs it.
        ++ p.lib.optionals p.stdenv.hostPlatform.isLinux [ p.clang ];
      env.GOTOOLCHAIN = "local";
      checks = p: {
        gofmt = {
          command = "drift=$(gofmt -l . | grep -v '^vendor/' || true); [ -z \"$drift\" ] || { echo \"gofmt drift: $drift\"; exit 1; }";
          quick = true;
          inBuildOf = mkPackage p;
        };
        vet = {
          command = "go vet ./...";
          quick = true;
          inBuildOf = mkPackage p;
        };
        test = {
          command = "go test ./...";
          quick = true;
          inBuildOf = mkPackage p;
        };
        race = {
          command = "CGO_ENABLED=1 CC=clang go test -race ./...";
          # The race detector needs clang, which is only in the devShell on Linux.
          linuxOnly = true;
          inBuildOf = mkPackage p;
        };
        # Evaluating the module runs its assertions; the unit is an x86_64-linux derivation.
        module = {
          drv = moduleCheck;
          linuxOnly = true;
        };
      };
      outputs = {
        nixosModules.default = defaultModule;
        nixosModules.emporiad = defaultModule;

        packages = forEachSystem (
          system:
          let
            pkg = mkPackage nixpkgs.legacyPackages.${system};
          in
          {
            default = pkg;
            emporiad = pkg;
          }
        );

        apps = forEachSystem (
          system:
          let
            pkg = mkPackage nixpkgs.legacyPackages.${system};
          in
          {
            default = {
              type = "app";
              program = nixpkgs.lib.getExe pkg;
              inherit (pkg) meta;
            };
          }
        );
      };
    };
}
