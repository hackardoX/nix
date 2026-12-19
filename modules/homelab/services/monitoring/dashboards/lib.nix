{ lib, ... }:
let
  # Grafana dashboards as data. default.nix mounts them into Grafana (file
  # provisioning) and check.nix validates every query in them.
  #
  # Panels point at a datasource variable (hidden, see dsVariable) instead of
  # a fixed uid: the provisioned datasources get a generated uid, and changing
  # it on a Grafana that already stored them makes provisioning fail.

  prometheus = {
    type = "prometheus";
    uid = "\${ds_prometheus}";
  };
  loki = {
    type = "loki";
    uid = "\${ds_loki}";
  };

  dsVariable = name: label: type: {
    inherit name label type;
    query = type;
    hide = 2;
    refresh = 1;
    current = { };
    options = [ ];
  };

  # A Loki label_values() variable. "All" is `.*`, not `.+`: a stream has a
  # `container` or a `unit`, never both, so each selector has to accept the
  # other one being empty.
  lokiLabelVariable = name: label: {
    inherit name label;
    type = "query";
    datasource = loki;
    query = {
      inherit label;
      refId = "LokiVariableQueryEditor-VariableQuery";
      stream = "";
      type = 1;
    };
    refresh = 2;
    sort = 1;
    multi = true;
    includeAll = true;
    allValue = ".*";
    current = {
      selected = true;
      text = [ "All" ];
      value = [ "$__all" ];
    };
  };

  # --- targets and thresholds ------------------------------------------------

  refIds = [
    "A"
    "B"
    "C"
    "D"
    "E"
    "F"
  ];

  mkTargets =
    ds: extra: targets:
    lib.imap0 (
      i: t:
      {
        datasource = ds;
        inherit (t) expr;
        legendFormat = t.legend or "";
        refId = builtins.elemAt refIds i;
      }
      // extra
    ) targets;

  green = {
    color = "green";
    value = null;
  };
  above = color: value: { inherit color value; };

  # Green, then orange at `warn`, then red at `crit`.
  warnCrit = warn: crit: [
    green
    (above "orange" warn)
    (above "red" crit)
  ];
  # Green until the value reaches 1.
  okUntilOne = [
    green
    (above "red" 1)
  ];
  noThresholds = [ green ];

  thresholds = steps: {
    mode = "absolute";
    inherit steps;
  };

  # --- panels ----------------------------------------------------------------
  # Each constructor takes the datasource first. `w` is the width in grid
  # columns (24 per row); `layout` turns it into a gridPos.

  reduceOptions = {
    calcs = [ "lastNotNull" ];
    fields = "";
    values = false;
  };

  stat =
    ds:
    {
      title,
      expr,
      w,
      unit ? "none",
      steps ? noThresholds,
      description ? "",
      extra ? { },
    }:
    {
      type = "stat";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds extra [ { inherit expr; } ];
      fieldConfig = {
        defaults = {
          inherit unit;
          thresholds = thresholds steps;
          color.mode = "thresholds";
        };
        overrides = [ ];
      };
      options = {
        inherit reduceOptions;
        colorMode = "value";
        graphMode = "area";
        justifyMode = "auto";
        orientation = "auto";
        textMode = "auto";
      };
    };

  timeseries =
    ds:
    {
      title,
      targets,
      w,
      unit ? "none",
      stack ? false,
      bars ? false,
      max ? null,
      description ? "",
      extra ? { },
    }:
    {
      type = "timeseries";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds extra targets;
      fieldConfig = {
        defaults = {
          inherit unit max;
          min = 0;
          color.mode = "palette-classic";
          custom = {
            drawStyle = if bars then "bars" else "line";
            lineWidth = 1;
            fillOpacity =
              if bars then
                80
              else if stack then
                30
              else
                10;
            showPoints = "never";
            spanNulls = false;
            stacking = {
              mode = if stack || bars then "normal" else "none";
              group = "A";
            };
          };
        };
        overrides = [ ];
      };
      options = {
        legend = {
          displayMode = "list";
          placement = "bottom";
          showLegend = true;
          calcs = [ ];
        };
        tooltip = {
          mode = "multi";
          sort = "desc";
        };
      };
    };

  # One bar per series, from an instant query (or the last point of a range).
  bargauge =
    ds:
    {
      title,
      targets,
      w,
      unit ? "none",
      max ? null,
      steps ? noThresholds,
      description ? "",
      extra ? { },
    }:
    {
      type = "bargauge";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds extra targets;
      fieldConfig = {
        defaults = {
          inherit unit max;
          min = 0;
          thresholds = thresholds steps;
          color.mode = "thresholds";
        };
        overrides = [ ];
      };
      options = {
        inherit reduceOptions;
        orientation = "horizontal";
        displayMode = "gradient";
        showUnfilled = true;
        valueMode = "color";
      };
    };

  logs =
    ds:
    {
      title,
      expr,
      w,
      description ? "",
    }:
    {
      type = "logs";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds {
        queryType = "range";
        maxLines = 500;
      } [ { inherit expr; } ];
      options = {
        showTime = true;
        showLabels = false;
        showCommonLabels = false;
        wrapLogMessage = true;
        prettifyLogMessage = false;
        enableLogDetails = true;
        dedupStrategy = "none";
        sortOrder = "Descending";
      };
    };

  # One marker per country: the transformations turn the one-series-per-country
  # result into a table, and the marker layer looks `field` up in Grafana's
  # countries gazetteer.
  geomap =
    ds:
    {
      title,
      expr,
      field,
      w,
      description ? "",
    }:
    {
      type = "geomap";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds { queryType = "instant"; } [ { inherit expr; } ];
      transformations = [
        {
          id = "labelsToFields";
          options.mode = "columns";
        }
        {
          id = "merge";
          options = { };
        }
      ];
      fieldConfig = {
        defaults = {
          color.mode = "thresholds";
          thresholds = thresholds noThresholds;
        };
        overrides = [ ];
      };
      options = {
        view = {
          id = "zero";
          lat = 20;
          lon = 0;
          zoom = 1;
        };
        controls = {
          showZoom = true;
          mouseWheelZoom = true;
        };
        basemap = {
          type = "default";
          name = "Basemap";
          config = { };
        };
        tooltip.mode = "details";
        layers = [
          {
            type = "markers";
            name = "Requests";
            tooltip = true;
            location = {
              mode = "lookup";
              lookup = field;
              gazetteer = "public/gazetteer/countries.json";
            };
            config = {
              showLegend = true;
              style = {
                size = {
                  field = "Value";
                  min = 4;
                  max = 30;
                  fixed = 5;
                };
                color.fixed = "dark-green";
                opacity = 0.6;
                symbol = {
                  fixed = "img/icons/marker/circle.svg";
                  mode = "fixed";
                };
              };
            };
          }
        ];
      };
    };

  # --- layout ----------------------------------------------------------------

  # rows: list of { title?, h?, panels }. A row with a title gets a header.
  # The panels of a row sit side by side, left to right, `h` grid units tall.
  layout =
    rows:
    let
      place =
        acc: r:
        let
          h = r.h or 8;
          header = lib.optional (r ? title) {
            type = "row";
            inherit (r) title;
            collapsed = false;
            panels = [ ];
            gridPos = {
              h = 1;
              w = 24;
              x = 0;
              inherit (acc) y;
            };
          };
          y0 = acc.y + builtins.length header;
          placed =
            (builtins.foldl'
              (a: p: {
                x = a.x + p.w;
                out = a.out ++ [
                  (
                    removeAttrs p [ "w" ]
                    // {
                      gridPos = {
                        inherit h;
                        inherit (p) w;
                        inherit (a) x;
                        y = y0;
                      };
                    }
                  )
                ];
              })
              {
                x = 0;
                out = [ ];
              }
              r.panels
            ).out;
        in
        {
          y = y0 + h;
          out = acc.out ++ header ++ placed;
        };
    in
    lib.imap1 (i: p: p // { id = i; })
      (builtins.foldl' place {
        y = 0;
        out = [ ];
      } rows).out;

  dashboard =
    {
      uid,
      title,
      variables,
      rows,
      tags ? [ ],
      from ? "now-6h",
    }:
    {
      inherit uid title;
      tags = [ "homelab" ] ++ tags;
      schemaVersion = 39;
      version = 1;
      editable = true;
      graphTooltip = 1;
      timezone = "browser";
      refresh = "1m";
      time = {
        inherit from;
        to = "now";
      };
      templating.list = variables;
      annotations.list = [ ];
      panels = layout rows;
    };

  # --- queries ---------------------------------------------------------------

  caddyAccess = ''{hostname=~".+", unit="caddy.service"} |= "http.log.access"'';
  # A bot is judged by its User-Agent (or the lack of one): a bot that lies
  # about it is not caught.
  botAgents = "bot|crawl|spider|slurp|scan|curl|wget|python|go-http|java|libwww|okhttp|axios|scrapy|headless|zgrab|masscan|nuclei|nmap|httpx|postman|fetch|monitor|probe|checker";
  caddyUa = ''| json ua=`request.headers["User-Agent"][0]` '';
  caddyBots = "${caddyAccess} ${caddyUa}| ua=~`(?i).*(${botAgents}).*|` ";
  caddyHumans = "${caddyAccess} ${caddyUa}| ua!~`(?i).*(${botAgents}).*|` ";

  prom = {
    stat = stat prometheus;
    timeseries = timeseries prometheus;
    bargauge = bargauge prometheus;
  };
  lk = {
    stat = stat loki;
    timeseries = timeseries loki;
    bargauge = bargauge loki;
    logs = logs loki;
    geomap = geomap loki;
  };
in
{
  flake.lib.grafana = {
    inherit
      dashboard
      dsVariable
      lokiLabelVariable
      warnCrit
      okUntilOne
      prom
      lk
      caddyAccess
      caddyBots
      caddyHumans
      ;
  };
}
