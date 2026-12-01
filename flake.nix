{
  description = "PostgreSQL Experiments";

  inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixpkgs-unstable/nixexprs.tar.zst";
  };

  outputs =
    {
      nixpkgs,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        overlays = [
          (final: prev: {
            ccacheWrapper = prev.ccacheWrapper.override {
              extraConfig = ''
                if [ -w /var/cache/ccache ]; then
                  export CCACHE_DIR=/var/cache/ccache
                  export CCACHE_MAXSIZE=20GiB
                  export CCACHE_COMPRESS=1
                  export CCACHE_UMASK=007
                  export CCACHE_SLOPPINESS=random_seed
                else
                  export CCACHE_DISABLE=1
                fi
              '';
            };
          })
        ];
      };
      stdenv = pkgs.ccacheStdenv;
      postgresql = pkgs.callPackage ./nix/pkgs/postgresql { inherit stdenv; };
    in
    {
      packages.${system} = {
        inherit postgresql;
        default = postgresql;
      };

      checks.${system} = {
        dump-restore = pkgs.testers.runNixOSTest {
          name = "postgresql-dump-restore";

          defaults =
            { config, ... }:
            {
              environment.systemPackages = [ postgresql ];
              system.stateVersion = config.system.nixos.release;
            };

          nodes =
            let
              database = {
                networking.firewall.allowedTCPPorts = [ 5432 ];
                users.groups.postgres = { };
                users.users.postgres = {
                  isSystemUser = true;
                  group = "postgres";
                };
              };
            in
            {
              source = database;
              target = database;
              control =
                { config, nodes, ... }:
                {
                  networking.nftables.enable = true;
                  networking.nftables.tables.pgbench = {
                    family = "ip";
                    content = ''
                      chain output {
                        type nat hook output priority dstnat; policy accept;
                        ip daddr ${config.networking.primaryIPAddress} tcp dport 5432 dnat to ${nodes.source.networking.primaryIPAddress}
                      }
                    '';
                  };
                };
            };

          testScript =
            { nodes, ... }:
            ''
              start_all()
              for machine in (source, target):
                  machine.wait_for_unit("multi-user.target")
                  machine.succeed("install -d -o postgres -g postgres /var/lib/postgresql")
                  machine.succeed("runuser -u postgres -- initdb -D /var/lib/postgresql")
                  machine.succeed("echo 'host all all samenet trust' >> /var/lib/postgresql/pg_hba.conf")
                  machine.succeed("runuser -u postgres -- pg_ctl -D /var/lib/postgresql -l /var/lib/postgresql/server.log -o '-h 0.0.0.0' start")
                  machine.succeed("runuser -u postgres -- createuser workload")
                  machine.succeed("runuser -u postgres -- createdb benchmark")

              control.wait_for_unit("nftables.service")
              control.succeed("pgbench --initialize --host=source --username=postgres benchmark")
              control.succeed("""
                  psql --host=source --username=postgres --dbname=benchmark -c '
                      GRANT SELECT, INSERT, UPDATE
                      ON ALL TABLES IN SCHEMA public
                      TO workload;
                  '
              """)
              print(control.succeed(r"""
                  set -euo pipefail
                  pgbench --host=${nodes.control.networking.primaryIPAddress} --username=workload --no-vacuum --connect --rate=100 --time=3600 --continue-on-error --progress=1 benchmark &
                  pgbench_pid=$!
                  sleep 3

                  cutover_start_ms=$(date +%s%3N)
                  # Drain active writes before revoking the first UPDATE in the default transaction.
                  psql --host=source --username=postgres --dbname=benchmark -c '
                      BEGIN;
                      LOCK TABLE pgbench_accounts IN SHARE MODE;
                      REVOKE UPDATE ON pgbench_accounts FROM workload;
                      COMMIT;
                  '
                  pg_dump --host=source --username=postgres --format=custom benchmark |
                      pg_restore --host=target --username=postgres --dbname=benchmark

                  psql --host=target --username=postgres --dbname=benchmark -c '
                      GRANT UPDATE
                      ON pgbench_accounts
                      TO workload;
                  '
                  nft 'flush chain ip pgbench output; add rule ip pgbench output ip daddr ${nodes.control.networking.primaryIPAddress} tcp dport 5432 dnat to ${nodes.target.networking.primaryIPAddress}'
                  cutover_end_ms=$(date +%s%3N)
                  printf 'Cutover took %d ms\n' "$((cutover_end_ms - cutover_start_ms))"
                  sleep 3

                  # A timed pgbench run handles SIGALRM and prints its normal summary.
                  kill -ALRM "$pgbench_pid"
                  wait "$pgbench_pid"
              """))
            '';
        };

        logical-replication = pkgs.testers.runNixOSTest {
          name = "postgresql-logical-replication";

          defaults =
            { config, ... }:
            {
              environment.systemPackages = [ postgresql ];
              system.stateVersion = config.system.nixos.release;
            };

          nodes =
            let
              database = {
                networking.firewall.allowedTCPPorts = [ 5432 ];
                users.groups.postgres = { };
                users.users.postgres = {
                  isSystemUser = true;
                  group = "postgres";
                };
              };
            in
            {
              source = database;
              target = database;
              control =
                { config, nodes, ... }:
                {
                  networking.nftables.enable = true;
                  networking.nftables.tables.pgbench = {
                    family = "ip";
                    content = ''
                      chain output {
                        type nat hook output priority dstnat; policy accept;
                        ip daddr ${config.networking.primaryIPAddress} tcp dport 5432 dnat to ${nodes.source.networking.primaryIPAddress}
                      }
                    '';
                  };
                };
            };

          testScript =
            { nodes, ... }:
            ''
              start_all()
              for machine in (source, target):
                  machine.wait_for_unit("multi-user.target")
                  machine.succeed("install -d -o postgres -g postgres /var/lib/postgresql")
                  machine.succeed("runuser -u postgres -- initdb -D /var/lib/postgresql")
                  machine.succeed("echo 'host all all samenet trust' >> /var/lib/postgresql/pg_hba.conf")
                  machine.succeed("runuser -u postgres -- pg_ctl -D /var/lib/postgresql -l /var/lib/postgresql/server.log -o '-h 0.0.0.0' start")
                  machine.succeed("runuser -u postgres -- createuser workload")
                  machine.succeed("runuser -u postgres -- createdb benchmark")

              control.wait_for_unit("nftables.service")
              control.succeed("pgbench --initialize --host=source --username=postgres benchmark")
              control.succeed("""
                  psql --host=source --username=postgres --dbname=benchmark -c '
                      GRANT SELECT, INSERT, UPDATE
                      ON ALL TABLES IN SCHEMA public
                      TO workload;
                  '
              """)
              print(control.succeed(r"""
                  set -euo pipefail
                  pgbench --host=${nodes.control.networking.primaryIPAddress} --username=workload --no-vacuum --connect --rate=100 --time=3600 --continue-on-error --progress=1 benchmark &
                  pgbench_pid=$!
                  sleep 3

                  pg_dump --host=source --username=postgres --schema-only benchmark |
                      psql --host=target --username=postgres --dbname=benchmark --set=ON_ERROR_STOP=1
                  psql --host=source --username=postgres --dbname=benchmark -c '
                      CREATE PUBLICATION benchmark
                      FOR ALL TABLES;
                  '
                  psql --host=target --username=postgres --dbname=benchmark -c "
                      CREATE SUBSCRIPTION benchmark
                      CONNECTION 'host=source user=postgres dbname=benchmark'
                      PUBLICATION benchmark;
                  "

                  wait_for_target() {
                      for attempt in {1..300}; do
                          result=$(psql --host=target --username=postgres --dbname=benchmark -Atc "$1")
                          if test "$result" = "$2"; then
                              return
                          fi
                          sleep 0.1
                      done
                      printf 'Timed out waiting for logical replication\n' >&2
                      return 1
                  }

                  wait_for_target "
                      SELECT count(*) > 0 AND bool_and(srsubstate = 'r')
                      FROM pg_subscription_rel;
                  " t

                  cutover_start_ms=$(date +%s%3N)
                  # Drain active writes before revoking the first UPDATE in the default transaction.
                  psql --host=source --username=postgres --dbname=benchmark -c '
                      BEGIN;
                      LOCK TABLE pgbench_accounts IN SHARE MODE;
                      REVOKE UPDATE ON pgbench_accounts FROM workload;
                      COMMIT;
                  '
                  # Every committed pgbench transaction adds one history row.
                  source_rows=$(psql --host=source --username=postgres --dbname=benchmark -Atc '
                      SELECT count(*)
                      FROM pgbench_history;
                  ')
                  wait_for_target '
                      SELECT count(*)
                      FROM pgbench_history;
                  ' "$source_rows"
                  psql --host=target --username=postgres --dbname=benchmark -c '
                      DROP SUBSCRIPTION benchmark;
                  '

                  psql --host=target --username=postgres --dbname=benchmark -c '
                      GRANT UPDATE
                      ON pgbench_accounts
                      TO workload;
                  '
                  nft 'flush chain ip pgbench output; add rule ip pgbench output ip daddr ${nodes.control.networking.primaryIPAddress} tcp dport 5432 dnat to ${nodes.target.networking.primaryIPAddress}'
                  cutover_end_ms=$(date +%s%3N)
                  printf 'Cutover took %d ms\n' "$((cutover_end_ms - cutover_start_ms))"
                  sleep 3

                  # A timed pgbench run handles SIGALRM and prints its normal summary.
                  kill -ALRM "$pgbench_pid"
                  wait "$pgbench_pid"
              """))
            '';
        };

        physical-replication = pkgs.testers.runNixOSTest {
          name = "postgresql-physical-replication";

          defaults =
            { config, ... }:
            {
              environment.systemPackages = [ postgresql ];
              system.stateVersion = config.system.nixos.release;
            };

          nodes =
            let
              database = {
                networking.firewall.allowedTCPPorts = [ 5432 ];
                users.groups.postgres = { };
                users.users.postgres = {
                  isSystemUser = true;
                  group = "postgres";
                };
              };
            in
            {
              source = database;
              target = database;
              control =
                { config, nodes, ... }:
                {
                  networking.nftables.enable = true;
                  networking.nftables.tables.pgbench = {
                    family = "ip";
                    content = ''
                      chain output {
                        type nat hook output priority dstnat; policy accept;
                        ip daddr ${config.networking.primaryIPAddress} tcp dport 5432 dnat to ${nodes.source.networking.primaryIPAddress}
                      }
                    '';
                  };
                };
            };

          testScript =
            { nodes, ... }:
            ''
              start_all()
              for machine in (source, target):
                  machine.wait_for_unit("multi-user.target")
                  machine.succeed("install -d -m 0700 -o postgres -g postgres /var/lib/postgresql")

              source.succeed("runuser -u postgres -- initdb -D /var/lib/postgresql")
              source.succeed("echo 'host all all samenet trust' >> /var/lib/postgresql/pg_hba.conf")
              source.succeed("echo 'host replication postgres samenet trust' >> /var/lib/postgresql/pg_hba.conf")
              source.succeed("runuser -u postgres -- pg_ctl -D /var/lib/postgresql -l /tmp/postgresql.log -o '-h 0.0.0.0' start")
              source.succeed("runuser -u postgres -- createuser workload")
              source.succeed("runuser -u postgres -- createdb benchmark")

              control.wait_for_unit("nftables.service")
              control.succeed("pgbench --initialize --host=source --username=postgres benchmark")
              control.succeed("""
                  psql --host=source --username=postgres --dbname=benchmark -c '
                      GRANT SELECT, INSERT, UPDATE
                      ON ALL TABLES IN SCHEMA public
                      TO workload;
                  '
              """)
              # Keep pgbench running while the test driver starts the standby on target.
              control.succeed("systemd-run --unit=pgbench --service-type=exec --property=KillSignal=SIGALRM ${postgresql}/bin/pgbench --host=${nodes.control.networking.primaryIPAddress} --username=workload --no-vacuum --connect --rate=100 --time=3600 --continue-on-error --progress=1 benchmark")
              control.succeed("sleep 3")
              target.succeed("runuser -u postgres -- pg_basebackup --host=source --username=postgres --pgdata=/var/lib/postgresql --checkpoint=fast --write-recovery-conf")
              target.succeed("runuser -u postgres -- pg_ctl -D /var/lib/postgresql -l /tmp/postgresql.log -o '-h 0.0.0.0' start || { cat /tmp/postgresql.log >&2; exit 1; }")

              print(control.succeed(r"""
                  set -euo pipefail
                  source_lsn=$(psql --host=source --username=postgres --dbname=benchmark -Atc 'SELECT pg_current_wal_insert_lsn();')
                  psql --host=target --username=postgres --dbname=benchmark -c "WAIT FOR LSN '$source_lsn' WITH (TIMEOUT '30s');"

                  cutover_start_ms=$(date +%s%3N)
                  # Drain active writes before revoking the first UPDATE in the default transaction.
                  psql --host=source --username=postgres --dbname=benchmark -c '
                      BEGIN;
                      LOCK TABLE pgbench_accounts IN SHARE MODE;
                      REVOKE UPDATE ON pgbench_accounts FROM workload;
                      COMMIT;
                  '
                  source_lsn=$(psql --host=source --username=postgres --dbname=benchmark -Atc 'SELECT pg_current_wal_insert_lsn();')
                  psql --host=target --username=postgres --dbname=benchmark -c "WAIT FOR LSN '$source_lsn' WITH (TIMEOUT '30s');"
                  test "$(psql --host=target --username=postgres --dbname=benchmark -Atc 'SELECT pg_promote();')" = t

                  psql --host=target --username=postgres --dbname=benchmark -c '
                      GRANT UPDATE
                      ON pgbench_accounts
                      TO workload;
                  '
                  nft 'flush chain ip pgbench output; add rule ip pgbench output ip daddr ${nodes.control.networking.primaryIPAddress} tcp dport 5432 dnat to ${nodes.target.networking.primaryIPAddress}'
                  cutover_end_ms=$(date +%s%3N)
                  printf 'Cutover took %d ms\n' "$((cutover_end_ms - cutover_start_ms))"
                  sleep 3
              """))
              control.succeed("systemctl is-active --quiet pgbench")
              control.succeed("systemctl stop pgbench")
              print(control.succeed("journalctl --unit=pgbench --no-pager --output=cat"))
            '';
        };
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [ ];
      };
    };
}
