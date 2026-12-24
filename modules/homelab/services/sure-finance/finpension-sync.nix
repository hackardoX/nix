{
  config,
  ...
}:
let
  reverseProxyPort = config.flake.meta.reverse-proxy.ports.sure-finance;

  # Finpension portfolio id -> id of the manual Sure account that receives its valuations.
  accounts = {
    vb = { };
    "3a" = { };
  };
  hosts = {
    vb = "vb.finpension.ch";
    "3a" = "3a.finpension.ch";
  };
in
{
  flake.modules.homeManager.homelab-sure-finance-finpension =
    {
      lib,
      osConfig,
      pkgs,
      ...
    }:
    let
      syncConfig = pkgs.writeText "finpension-sync.json" (
        builtins.toJSON {
          appVersion = "8.0.1";
          countryCode = "FR";
          sureUrl = "http://localhost:${toString reverseProxyPort}";
          products = lib.mapAttrs (product: host: {
            inherit host;
            accounts = accounts.${product};
          }) hosts;
        }
      );

      sync = pkgs.writers.writePython3Bin "finpension-sync" {
        flakeIgnore = [ "E501" ];
      } (builtins.readFile ./finpension-sync.py);

      secrets = osConfig.sops.secrets;
      mkService = description: days: {
        Unit = {
          inherit description;
          After = [ "network-online.target" ];
          Wants = [ "network-online.target" ];
        };
        Service = {
          Type = "oneshot";
          ExecStart = "${lib.getExe sync} ${toString days}";
          Environment = [
            "FINPENSION_SYNC_CONFIG=${syncConfig}"
            "FINPENSION_MOBILE_FILE=${secrets."sure-finance/finpension_mobile".path}"
            "FINPENSION_PASSWORD_FILE=${secrets."sure-finance/finpension_password".path}"
            "FINPENSION_TOTP_SECRET_FILE=${secrets."sure-finance/finpension_totp_secret".path}"
            "SURE_API_KEY_FILE=${secrets."sure-finance/sure_api_key".path}"
          ];
        };
      };
    in
    lib.mkIf (lib.any (a: a != { }) (lib.attrValues accounts)) {
      systemd.user.services = {
        finpension-sync = mkService "Push Finpension portfolio values to Sure (last 7 days)" 7;
        # Run by hand once: systemctl --user start finpension-backfill
        finpension-backfill = mkService "Push the full Finpension history to Sure" 0;
      };

      systemd.user.timers.finpension-sync = {
        Unit.Description = "Daily Finpension sync to Sure";
        Timer = {
          OnCalendar = "daily";
          Persistent = true;
        };
        Install.WantedBy = [ "timers.target" ];
      };
    };
}
