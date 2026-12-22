# Optimized January quiz backend
- Baseline: GitHub main commit a1fa8d8a5c10a195e5856cb19a5c7554256d86b5 (Program.cs blob a4d361a8cfef9679275ec99d393ef9e15485da6a).
- Requires the companion service-role-only Supabase 220 migration before deployment; roll back app revision to the baseline to use legacy 208 quota functions / 209 checkpoint writer.
- One active job, two waiting jobs, 20-second wait, endpoint contracts, access checks, cache key, excerpt numbering and 30-question request maximum unchanged.
- Provider order is unchanged. The model-aware RPC skips a locally exhausted provider before any HTTP generation request; upstream fallback still respects existing status and cooldown policies. No additional provider credentials or services are configured.
- Each attempt builds the actual source context for the selected provider and validates evidence against only those excerpts. Up to four for Gemini with qualifying context; otherwise two. An expanded reservation rejected for player/minute budget tries the compact context once before ending/routing.
- The test harness calls localhost with dummy authorization and substitute transports only. It exercises full 30-question completion, provider-local quota skipping, compact retry, durable checkpoint carryover, full 8-route fallback, and no FreeAI on permanent failure. No live AI requests and no student records.
- Run: `DOTNET=/path/to/dotnet python3 verification/test_optimized.py`.
- Not tested here: real-provider responses and performance, live Render deployment, production Supabase path, paid-plan or account/credential configuration.

- Final polish adds one bounded recovery batch and Pacific-midnight quota cooldown tests (winter/summer/DST, preserving longer Retry-After). Seven-valid-question responses are tested to complete a 30-question quiz in five attempts with one generation reservation.

## January polish and atomic quota reservation
This revision retains two extra batch recovery attempts and Pacific-midnight Google quota reset handling. Requires service-only reserve221, plus the existing 220 settlement/checkpoint functions. A first accepted reservation and daily quiz charge now occur in one database transaction. Queued, locally rejected or globally exhausted attempts never accepted by quota accounting do not consume a generation. Checkpoint resumes continue without another daily generation charge.

FreeAI recovery after the final Gemma is limited to an ordinary JSON-envelope response with nonempty text, one explicitly finished STOP/MAX_TOKENS candidate and no reported block. Malformed quiz JSON or zero validated questions may then try the final backup. Missing/invalid envelope, prompt block, policy finish or blocked safety rating does not qualify. No change to the existing permanent HTTP error rule.

- Final build: migration 221 is additive and preserves 220/208/209 for rollback. The complete 14-case synthetic endpoint suite and five atomic SQL regression groups passed. No live provider requests or settings changes.
