{
  config,
  inputs,
  lib,
  ...
}:
{
  configurations.nixos.HomeLab.module =
    nixosArgs@{ pkgs, ... }:
    {
      networking = {
        hostName = config.flake.meta.hosts.HomeLab.hostName;
        networkmanager = {
          enable = true;
          wifi.backend = "iwd";
        };
        firewall.allowedTCPPorts = [
          22
          80
          443
        ];
        useDHCP = lib.mkForce true;
        # IPv4 only: this host has no IPv6 route. Go resolvers hard-fail on
        # unreachable IPv6 nameservers (breaks Caddy's ACME DNS propagation
        # check), so none are listed.
        nameservers = lib.mkDefault [
          # Cloudflare DNS
          "1.1.1.1"
          "1.0.0.1"
          # Google DNS
          "8.8.8.8"
          "8.8.4.4"
        ];
      };

      services.avahi = {
        enable = true;
        settings.publish = {
          disable-publishing = false;
          publish-addresses = true;
          publish-workstation = true;
        };
      };

      # The whole file is decrypted: sops-nix cannot extract list items, and the
      # SSIDs are encrypted too, so the service below reads them at runtime.
      sops.secrets.wifi = {
        sopsFile = "${inputs.self}/secrets/hosts/HomeLab/secrets.yaml";
        key = "";
        format = "yaml";
        group = "wheel";
        # The script reads a fixed path, so the unit itself does not change with the secret.
        restartUnits = [ "setup-iwd-wifi.service" ];
      };

      systemd.services.setup-iwd-wifi = {
        description = "Configure iwd WiFi PSK from sops-nix secrets";
        wantedBy = [ "multi-user.target" ];
        path = [ pkgs.yq-go ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail

          secrets_file="${nixosArgs.config.sops.secrets.wifi.path}"

          if [ ! -f "$secrets_file" ]; then
            echo "WiFi secrets not available. Skipping iwd PSK setup."
            exit 0
          fi

          # iwd names the file after the SSID, or "=<hex>" if the SSID holds
          # anything but letters, digits, space, "-" and "_".
          plain_ssid='^[A-Za-z0-9 _-]+$'
          psk_name() {
            if [[ "$1" =~ $plain_ssid ]]; then
              printf '%s' "$1"
            else
              printf '=%s' "$(printf '%s' "$1" | od -An -vtx1 | tr -d ' \n')"
            fi
          }

          count=$(yq '.wifi | length' "$secrets_file")
          for ((i = 0; i < count; i++)); do
            ssid=$(yq ".wifi[$i].ssid // \"\"" "$secrets_file")
            new_pass=$(yq ".wifi[$i].password // \"\"" "$secrets_file")

            if [ -z "$ssid" ] || [ -z "$new_pass" ]; then
              echo "WiFi entry $i has no ssid or password. Skipping."
              continue
            fi

            psk_file="/var/lib/iwd/$(psk_name "$ssid").psk"
            current_pass=$(grep -oP '^Passphrase=\K.*' "$psk_file" 2>/dev/null || true)

            if [ "$current_pass" = "$new_pass" ]; then
              echo "WiFi password for entry $i is unchanged."
              continue
            fi

            install -Dm600 /dev/null "$psk_file"
            printf '[Security]\nPassphrase=%s\n' "$new_pass" > "$psk_file"

            echo "WiFi PSK for entry $i updated. iwd will use it on next connection attempt."
          done
        '';
      };
    };
}
