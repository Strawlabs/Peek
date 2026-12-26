/**
 * The Peek gateway's screens: Spend analytics, Gateway reports, Governance,
 * Gateway keys, and the telemetry section on the Overview. Hidden for launch,
 * because the current gateway refuses every Peek key and Phase 2 replaces it.
 * Set to true to bring them back; nothing else needs to change.
 */
export const GATEWAY_SCREENS_ENABLED: boolean = false;

export const GATEWAY_SCREENS: readonly string[] = ['spend', 'reports', 'governance', 'integrations'];
