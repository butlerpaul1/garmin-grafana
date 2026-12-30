# Azure Container Apps deployment

The root Bicep template deploys an Azure Container Apps environment, an InfluxDB app, a Grafana app, Azure Files shares, and a scheduled Garmin Container Apps job. The fetcher job uses `RUN_ONCE=true` and persists its Garmin session tokens between executions.

## Schedule

`scheduleStartHour` and `scheduleEndHour` are inclusive UTC hour values. The default `6` and `21` produce `0 6-21 * * *`: once at the top of every hour from 06:00 through 21:00 UTC. Override them with repository variables `SCHEDULE_START_HOUR` and `SCHEDULE_END_HOUR`.

## One-time setup

1. Create the Azure resource group.
2. Create a Microsoft Entra identity and federated GitHub credential for the `production` GitHub environment. Assign only the resource-group permissions needed for deployments. The workflow uses OIDC, so no Azure client secret is needed.
3. Add GitHub repository secrets: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `GARMINCONNECT_EMAIL`, `GARMINCONNECT_BASE64_PASSWORD`, `INFLUXDB_PASSWORD`, and `GRAFANA_ADMIN_PASSWORD`.
4. Add repository variables `AZURE_RESOURCE_GROUP` and `AZURE_NAME_PREFIX`. If the registry is in a different resource group, set `ACR_RESOURCE_GROUP`. Optionally set `SCHEDULE_START_HOUR` and `SCHEDULE_END_HOUR`.
5. Grant the GitHub Actions deployment identity `AcrPush` on the existing `butlerpaul1` registry. The Bicep deployment identity also needs permission to create role assignments on the registry so it can grant `AcrPull` to the Container Apps identities.
6. Push to `main` or run the workflow manually.

The password for Garmin is the base64-encoded value expected by this project, not an encryption format. Keep it only in GitHub Secrets and Container Apps secrets. Container Apps pulls images from `butlerpaul1.azurecr.io` using managed identities; no registry password is stored in GitHub or the app configuration.

## Local one-shot run

Compose builds the fetcher from the checked-out source. To run a single cycle against the local InfluxDB and token volume:

```bash
docker compose build garmin-fetch-data
docker compose run --rm -e RUN_ONCE=true -e MANUAL_START_DATE= -e MANUAL_END_DATE= garmin-fetch-data
```

Normal `docker compose up -d garmin-fetch-data` behavior remains continuous because `RUN_ONCE` defaults to false.
