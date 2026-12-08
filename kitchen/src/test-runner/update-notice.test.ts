import { describe, expect, test } from 'bun:test';
import { UpdateNotice } from './update-notice';

const failed = (message: string) => ({ status: 'error', message });
const completed = { status: 'complete', message: 'Update succeeded' };

describe('Kitchen update notice ordering', () => {
  test('shows a startup failure while a fresh check and download succeed', () => {
    const notice = new UpdateNotice();
    notice.observe({ status: 'checking', message: 'Checking' });
    notice.seedHistory([failed('Close the installation folder and retry')]);
    for (const status of ['checking', 'downloading', 'download-complete', 'update-ready']) {
      notice.observe({ status, message: 'Preparing another attempt' });
      expect(notice.message).toBe('Close the installation folder and retry');
    }
  });

  test('seeds the latest result in startup history', () => {
    const failedLast = new UpdateNotice();
    failedLast.seedHistory([completed, failed('New attempt failed')]);
    expect(failedLast.message).toBe('New attempt failed');

    const succeededLast = new UpdateNotice();
    succeededLast.seedHistory([failed('Old failure'), completed]);
    expect(succeededLast.message).toBe('');
  });

  test('an older history success cannot clear a newer live failure', () => {
    const notice = new UpdateNotice();
    notice.observe(failed('Current attempt failed'));
    notice.seedHistory([completed]);
    expect(notice.message).toBe('Current attempt failed');
  });

  test('an older history failure cannot replace a newer live success', () => {
    const notice = new UpdateNotice();
    notice.observe(completed);
    notice.seedHistory([failed('Old failure')]);
    expect(notice.message).toBe('');
  });

  test('retry or dismissal while history is pending prevents stale revival', () => {
    const notice = new UpdateNotice();
    notice.dismiss();
    notice.seedHistory([failed('Already dismissed')]);
    expect(notice.message).toBe('');
    notice.observe(failed('Retry failed for a new reason'));
    expect(notice.message).toBe('Retry failed for a new reason');
  });

  test('later history replay cannot revive a dismissed notice', () => {
    const notice = new UpdateNotice();
    const history = [failed('Old failure')];
    notice.seedHistory(history);
    notice.dismiss();
    notice.seedHistory(history);
    expect(notice.message).toBe('');
  });
});
