/**
 * The wire contract between a self-hosted NoNox instance and the hosted
 * hosted service (app.nonox.levelpartner.ai/api/connect/*). The definitions live in
 * the MIT package packages/hosted-contract (published as
 * @nonox/hosted-contract) so that either side can be implemented outside
 * this repository; this module re-exports them for in-repo callers.
 *
 * Background: a self-hosted instance runs everything itself except the
 * services only NoNox can operate (bank sync via our PSD2/AISP
 * credentials, the Skatteverket API client, TIC org lookup, the migration
 * gateway). Those go through the hosted service, authenticated by a
 * API key (`nonox_hk_...`). Enforcement is key auth at the hosted
 * proxy, never a licence check inside the instance.
 */

export {
  CONNECTOR_KEY_PREFIX,
  CONNECTOR_KEY_HEADER,
  CONNECTOR_ENTITLEMENTS_PATH,
  DEFAULT_CONNECT_BASE_URL,
  type ConnectorKeyStatus,
  type ConnectorEntitlements,
  type ConnectorSyncReport,
} from '@nonox/hosted-contract'
