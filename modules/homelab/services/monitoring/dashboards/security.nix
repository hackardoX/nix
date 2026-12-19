{ config, ... }:
let
  inherit (config.flake.lib.grafana)
    dashboard
    dsVariable
    warnCrit
    okUntilOne
    prom
    lk
    caddyAccess
    caddyBots
    ;

  sshd = ''{hostname=~".+", unit="sshd.service"}'';
  # sshd logs both "Invalid user x" and "Failed password for invalid user x"
  # for one attempt, so the second form is left out.
  sshFailed = "${sshd} |~ `Failed (password|publickey)|Invalid user` !~ `Failed password for invalid user`";
  sshAccepted = "${sshd} |~ `Accepted (password|publickey)`";
  sshWho = ''| regexp `(?:for|user) (?:invalid user )?(?P<user>\S+) from (?P<ip>[0-9a-fA-F:.]+)` '';
  # Logged when a scenario overflows: "Ip <ip> performed '<scenario>' (...)".
  crowdsecDetections = ''{hostname=~".+", unit="crowdsec.service"} |= "performed"'';
  crowdsecWho = ''| regexp `Ip (?P<ip>\S+) performed '(?P<scenario>[^']+)'` '';
  fail2banBans = ''{hostname=~".+", unit="fail2ban.service"} |~ `\] Ban `'';

  security = dashboard {
    uid = "homelab-security";
    title = "Security";
    tags = [ "security" ];
    from = "now-24h";
    variables = [
      (dsVariable "ds_prometheus" "Prometheus" "prometheus")
      (dsVariable "ds_loki" "Loki" "loki")
    ];
    rows = [
      {
        title = "SSH";
        h = 4;
        panels = [
          (lk.stat {
            title = "Failed attempts";
            w = 6;
            steps = warnCrit 20 200;
            extra.queryType = "instant";
            expr = "sum(count_over_time(${sshFailed} [$__range])) or vector(0)";
          })
          (lk.stat {
            title = "Accepted logins";
            w = 6;
            extra.queryType = "instant";
            expr = "sum(count_over_time(${sshAccepted} [$__range])) or vector(0)";
          })
          (lk.stat {
            title = "fail2ban bans";
            w = 6;
            extra.queryType = "instant";
            description = "Bans by the sshd jail in the selected range.";
            expr = "sum(count_over_time(${fail2banBans} [$__range])) or vector(0)";
          })
          (prom.stat {
            title = "SSH scenario overflows";
            w = 6;
            steps = okUntilOne;
            description = "CrowdSec SSH scenarios that overflowed in the selected range.";
            expr = ''sum(increase(cs_bucket_overflowed_total{name=~".*ssh.*"}[$__range])) or vector(0)'';
          })
        ];
      }
      {
        h = 8;
        panels = [
          (lk.timeseries {
            title = "Failed attempts";
            w = 12;
            bars = true;
            extra.queryType = "range";
            targets = [
              {
                expr = "sum(count_over_time(${sshFailed} [$__auto]))";
                legend = "failed";
              }
              {
                expr = "sum(count_over_time(${sshAccepted} [$__auto]))";
                legend = "accepted";
              }
            ];
          })
          (lk.bargauge {
            title = "Top source IPs";
            w = 6;
            extra.queryType = "instant";
            targets = [
              {
                expr = "topk(10, sum by (ip) (count_over_time(${sshFailed} ${sshWho}[$__range])))";
                legend = "{{ip}}";
              }
            ];
          })
          (lk.bargauge {
            title = "Top usernames tried";
            w = 6;
            extra.queryType = "instant";
            targets = [
              {
                expr = "topk(10, sum by (user) (count_over_time(${sshFailed} ${sshWho}[$__range])))";
                legend = "{{user}}";
              }
            ];
          })
        ];
      }
      {
        h = 9;
        panels = [
          (lk.logs {
            title = "Failed and accepted logins";
            w = 24;
            expr = "${sshd} |~ `Failed (password|publickey)|Invalid user|Accepted`";
          })
        ];
      }
      {
        title = "CrowdSec health";
        h = 4;
        panels = [
          (prom.stat {
            title = "Lines parsed (24h)";
            w = 6;
            description = "Log lines the parsers understood. Zero for a source that should be busy means the agent is blind.";
            expr = "sum(increase(cs_parser_hits_ok_total[24h])) or vector(0)";
          })
          (prom.stat {
            title = "Lines not parsed (24h)";
            w = 6;
            expr = "sum(increase(cs_parser_hits_ko_total[24h])) or vector(0)";
          })
          (prom.stat {
            title = "Bouncer requests (1h)";
            w = 6;
            description = "Requests to the local API by the bouncers (Caddy, firewall). Zero means nothing is enforcing the decisions.";
            expr = "sum(increase(cs_lapi_bouncer_requests_total[1h])) or vector(0)";
          })
          (prom.stat {
            title = "Active decisions";
            w = 6;
            expr = "sum(cs_active_decisions) or vector(0)";
          })
        ];
      }
      {
        h = 8;
        panels = [
          (prom.timeseries {
            title = "Lines parsed by source";
            w = 12;
            targets = [
              {
                expr = "sum by (source) (rate(cs_parser_hits_ok_total[$__rate_interval]))";
                legend = "{{source}}";
              }
            ];
          })
          (prom.timeseries {
            title = "Bouncer requests";
            w = 12;
            targets = [
              {
                expr = "sum by (bouncer) (rate(cs_lapi_bouncer_requests_total[$__rate_interval]))";
                legend = "{{bouncer}}";
              }
            ];
          })
        ];
      }
      {
        title = "CrowdSec detections";
        h = 8;
        panels = [
          (lk.bargauge {
            title = "Detected IPs";
            w = 8;
            extra.queryType = "instant";
            targets = [
              {
                expr = "topk(10, sum by (ip) (count_over_time(${crowdsecDetections} ${crowdsecWho}[$__range])))";
                legend = "{{ip}}";
              }
            ];
          })
          (lk.bargauge {
            title = "Scenarios";
            w = 8;
            extra.queryType = "instant";
            targets = [
              {
                expr = "topk(10, sum by (scenario) (count_over_time(${crowdsecDetections} ${crowdsecWho}[$__range])))";
                legend = "{{scenario}}";
              }
            ];
          })
          (lk.bargauge {
            title = "Top countries (Caddy)";
            w = 8;
            description = "Country of the client, looked up by Alloy from the DB-IP database. LAN and VPN clients have none.";
            extra.queryType = "instant";
            targets = [
              {
                expr = ''topk(10, sum by (geoip_country_name) (count_over_time(${caddyAccess} | geoip_country_name != "" [$__range])))'';
                legend = "{{geoip_country_name}}";
              }
            ];
          })
        ];
      }
      {
        title = "Where requests come from";
        h = 12;
        panels = [
          (lk.geomap {
            title = "Requests by country (Caddy)";
            w = 12;
            field = "geoip_country_code";
            description = "Country of the client, looked up by Alloy. LAN and VPN clients have none.";
            expr = ''sum by (geoip_country_code) (count_over_time(${caddyAccess} | geoip_country_code != "" [$__range]))'';
          })
          (lk.geomap {
            title = "Bot requests by country (Caddy)";
            w = 12;
            field = "geoip_country_code";
            description = "Same, for requests whose User-Agent looks like a bot.";
            expr = ''sum by (geoip_country_code) (count_over_time(${caddyBots} | geoip_country_code != "" [$__range]))'';
          })
        ];
      }
      {
        h = 9;
        panels = [
          (lk.logs {
            title = "CrowdSec detections";
            w = 24;
            expr = crowdsecDetections;
          })
        ];
      }
    ];
  };
in
{
  flake.meta.monitoring.dashboards.homelab-security = security;
}
