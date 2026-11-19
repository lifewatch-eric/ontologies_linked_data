# Recovering an interrupted federation metadata write

This command is an operator action on the configured **private** backend. It is not an automatic stale-lock cleanup and is not exposed through the public API. No deployment or live recovery is implied by this document.

## What is retained

Before creating reference records or publishing metadata, synchronization atomically acquires the RDF reservation together with a journal containing the target submission, previous affected RDF triples, expected Agent changes, and IDs of reference records it may create. The journal uses a dedicated, untyped recovery graph on the private store. It contains metadata, potentially private, and must not be exported to public projections or logs. It contains no source API keys or user credential records.

The existing publication marker distinguishes a published snapshot from a reservation that has not published (or has already been restored). Success atomically updates the timestamp and deletes the reservation and journal. Caught failures still attempt normal compensation. A dead process retains enough information for another process to restore the RDF snapshot and finish cleanup.

## Inspect and recover

1. Load the approved backend/bootstrap configuration for the intended environment, which must configure LinkedData's private RDF connection and Redis settings. Do not use the disposable test bootstrap on a deployed system. Do not print its contents or pass an API key on the command line.
2. Read status using an existing local administrator. This does not release the reservation:

   ```sh
   bundle exec ruby bin/federation_metadata_recover --config /absolute/path/to/approved-bootstrap.rb --user ADMIN_USERNAME
   ```

   It reports the opaque reservation token, target, publication flag and journal availability, never snapshot contents or credentials. No active reservation requires no recovery. A missing journal requires manual investigation from protected backups; there is no force-unlock option.
3. Quiesce **all** federation metadata writers: manual API requests, Cron workers and other recovery processes. Confirm the interrupted process has exited and cannot resume, and prevent supervisors from restarting a writer during recovery. Keep writers stopped through verification. A Redis lease expiring does not prove a process is dead. Take a protected backup of the affected private metadata and journal before recovery.
4. Wait for the existing Redis lease to expire if the dead writer left it behind (default 300 seconds). Never flush Redis or remove the RDF reservation to bypass a busy result. Then supply the exact inspected token:

   ```sh
   bundle exec ruby bin/federation_metadata_recover --config /absolute/path/to/approved-bootstrap.rb --user ADMIN_USERNAME --token RESERVATION_UUID --confirm-writers-stopped
   ```

5. Verify the previous metadata/timestamp, shared Agent details, search/cache reads, retained referenced helpers and released reservation. Inspect processing jobs before retrying: a parser job may have been accepted before the crash, and recovery deliberately neither cancels nor re-enqueues it. A backup or process interruption can leave an external queue outcome uncertain.
6. Re-enable writers only after verification. The independent nightly schedule and first-sync correspondence activation retain their separate release gates.

## Recovery guarantees and conflicts

- Only an administrator with an exact current reservation token and stopped-writer confirmation may run recovery. The command also takes the existing global Redis metadata lock.
- Published RDF is restored in one guarded update. A changed submission revision or unexpected Agent data stops recovery and retains the reservation/journal for investigation; a newer write is not overwritten.
- Restoration uses original RDF terms, including language tags and datatypes. Only affected predicates are restored; local workflow fields and permissions are not copied.
- Recovery refreshes the existing indexes/cache and deletes only planned new helper records with no incoming references. Adopted records are retained. If a prior attempt deleted a helper's RDF but died before its external cleanup, retry reconstructs an ID-only tombstone to finish unindex/cache invalidation; a dangling incoming reference instead requires investigation.
- If recovery stops after RDF restoration, its publication marker is already cleared but the journal remains. After confirming that recovery process is dead and its Redis lease has expired, rerun the command with the still-current token to finish indexing and cleanup.
- Reservation release and journal deletion happen together only after cleanup succeeds. Failure leaves a safe global block. Do not clear it merely to make the warning disappear.

Tests cover process termination before helper writes, after helper creation, immediately after RDF publication and after final commit; recovery in a fresh Ruby interpreter; interrupted recovery/retry; and conflicting newer submission/Agent edits. Deployment/DEV acceptance is still required.
