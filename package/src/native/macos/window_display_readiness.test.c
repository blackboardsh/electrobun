#include "window_display_readiness.h"
#undef NDEBUG
#include <assert.h>
#include <stdio.h>

int main(void) {
  WindowDisplayReadinessBudget budget = windowDisplayReadinessBudget(100, 102);
  assert(windowDisplayReadinessPending(&budget, 106.9));
  assert(!windowDisplayReadinessPending(&budget, 107));

  // Reproduce the Intel runner: one placement returns after the original
  // observation budget. The real inventory must still receive a full window.
  windowDisplayPlacementCompleted(&budget, 108);
  assert(windowDisplayReadinessPending(&budget, 108));
  assert(windowDisplayReadinessPending(&budget, 112.9));
  assert(!windowDisplayReadinessPending(&budget, 113));

  // Topology changes may require another placement, but cannot keep startup
  // alive indefinitely. Even a placement completing after the cap fails.
  windowDisplayPlacementCompleted(&budget, 129);
  assert(windowDisplayReadinessPending(&budget, 129.9));
  assert(!windowDisplayReadinessPending(&budget, 130));
  windowDisplayPlacementCompleted(&budget, 131);
  assert(!windowDisplayReadinessPending(&budget, 131));

  // Setup before the first observation also counts toward the startup cap.
  budget = windowDisplayReadinessBudget(100, 129);
  assert(windowDisplayReadinessPending(&budget, 129.9));
  assert(!windowDisplayReadinessPending(&budget, 130));
  puts("PASS: display readiness observes slow placement within a fixed startup limit");
  return 0;
}
