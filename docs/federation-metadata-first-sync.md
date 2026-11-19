# First federation metadata synchronization

Each local submission requires curator confirmation of its exact canonical numbered resource before its first synchronization. Matching numeric IDs select the intended source endpoint; version labels and dates alone do not prove that legacy submissions correspond. There is no cross-ID override or history import.

## Curator flow

1. Open an existing federated submission and choose **Sync Metadata**. EcoPortal identifies the source from pullLocation and the configured federation catalog, then validates a complete source snapshot without saving metadata, indexing, queueing processing or writing success provenance.
2. Review the local/source acronyms, submission IDs, optional versions/releases and key-free canonical submission link. Cancel if the submissions do not correspond or further investigation is needed.
3. Choose **Confirm and synchronize**. The server saves the protected correspondence independently of sync success, then executes the ordinary synchronization service. A successful save advances last success; a failed first sync retains the correspondence and local last-good metadata for retry.
4. Later manual and nightly runs use the saved correspondence. Every new local submission needs its own review. Source/local resource identity changes require another confirmation; credential rotation or equivalent pullLocation query cleanup does not.

The existing API restriction on creating canonical-source submissions with arbitrary caller-supplied managed metadata remains. This change enables first review for existing records, including records produced by the ordinary file-pull path; it does not redesign creation/import workflows.

## API contract

- GET /ontologies/:acronym/submissions/:id/metadata_sync returns local state and correspondence_confirmed. It does not contact the remote source or perform synchronization.
- Authorized POST to the same path with /preview appended returns state=review, local/source resource information and review_token after remote validation. No metadata or approval is saved. Tokens expire after 600 seconds.
- Authorized POST metadata_sync with review_token confirms and synchronizes. The token binds the authenticated actor, local resource, canonical numbered URI and current internal revision. It is single-use and cannot choose another source, metadata payload or field policy.
- POST metadata_sync without a token runs only if the persisted correspondence is already valid. A stale, expired, replayed or wrong-actor token returns 409/review_expired. Missing correspondence returns 409/submission_correspondence_required; source/validation failures preserve local metadata and return bounded error codes.
- All responses are no-store. Ordinary PATCH cannot set metadataSyncApprovedSource or other sync provenance. The approval field is excluded from editable/native serialization and search; it belongs to neither the 86 synchronized fields nor the spreadsheet's local field list.

Source credentials remain in the server-side federation catalog and HTTPS authorization headers. The review nonce contains no source credentials or copied metadata; its Redis payload contains only resource/actor identities and revision. Existing Rails parameter filtering covers review_token. Review pages distinguish expired confirmation from source outages and escape displayed remote text.

The shared library rechecks approval from stored state on every run; previous success alone does not approve a resource. Cron cannot issue confirmations and does not copy approval into a new submission. Durable crash-recovery snapshots include approval so rollback preserves a previously confirmed correspondence without fabricating a success timestamp.

Scheduling still defaults off. Remote dependency pins, full browser acceptance, private-reference limitations and authorized DEV/PROD rollout remain separate release gates. The code does not automatically approve uncertain SFWO/STY or other legacy pairs.
