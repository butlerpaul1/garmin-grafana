FROM grafana/grafana:11.6.0

ENV GF_PLUGINS_PREINSTALL=marcusolsson-hourly-heatmap-panel

COPY Grafana_Datasource/ /etc/grafana/provisioning/datasources/
COPY Grafana_Dashboard/ /etc/grafana/provisioning/dashboards/
