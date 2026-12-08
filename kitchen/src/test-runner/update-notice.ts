type UpdateNoticeEntry = { status: string; message: string };

/** Keep the current result separate from rows replayed in the history panel. */
export class UpdateNotice {
  private currentMessage = '';
  private currentDecision = false;
  private historySeeded = false;

  get message(): string {
    return this.currentMessage;
  }

  show(message: string): void {
    this.currentDecision = true;
    this.currentMessage = message;
  }

  dismiss(): void {
    this.show('');
  }

  observe(entry: UpdateNoticeEntry): void {
    if (entry.status === 'error') this.show(entry.message);
    else if (entry.status === 'complete') this.dismiss();
  }

  seedHistory(entries: readonly UpdateNoticeEntry[]): void {
    if (this.historySeeded) return;
    this.historySeeded = true;
    // A live result, retry, or dismissal can arrive while the history RPC is
    // pending. Its decision takes precedence over that older snapshot.
    if (this.currentDecision) return;
    for (const entry of entries) {
      if (entry.status === 'error') this.currentMessage = entry.message;
      else if (entry.status === 'complete') this.currentMessage = '';
    }
  }
}
