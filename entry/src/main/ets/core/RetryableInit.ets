/**
 * RetryableInit.ets — one-shot async initializer whose FAILURE is not cached.
 *
 * The core layer (preferences, HUKS vault, CoreServices) must initialize
 * exactly once per process, but a transient failure (locked preferences
 * file, TEE hiccup, timeout) must not poison the process forever (P1-APP-9).
 *
 * Semantics:
 *  - the first caller runs the initializer; concurrent callers share the
 *    same in-flight promise (no duplicate work);
 *  - on success the gate is completed and every later call resolves
 *    immediately without re-running the initializer;
 *  - on failure the in-flight slot is cleared, so the NEXT call retries.
 */
export class RetryableInit {
  private inFlight: Promise<void> | null = null;
  private completed: boolean = false;

  /** Whether the initializer has completed successfully at least once. */
  isCompleted(): boolean {
    return this.completed;
  }

  /** Runs (or joins) the one-shot initialization. */
  run(initializer: () => Promise<void>): Promise<void> {
    if (this.completed) {
      return Promise.resolve();
    }
    const pending: Promise<void> | null = this.inFlight;
    if (pending !== null) {
      return pending;
    }
    let attempt: Promise<void>;
    try {
      attempt = initializer().then((): void => {
        this.completed = true;
        this.inFlight = null;
      }).catch((err: Error): void => {
        // Clear the slot BEFORE rethrowing so the next caller can retry.
        this.inFlight = null;
        throw err;
      });
    } catch (err) {
      // Synchronous throw from the initializer: surface it as a rejection.
      this.inFlight = null;
      return Promise.reject(err as Error);
    }
    this.inFlight = attempt;
    return attempt;
  }
}
