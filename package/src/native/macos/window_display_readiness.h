#pragma once

#include <stdbool.h>

// Test-host deadlines, independent of the clock so slow WindowServer commits
// can be covered without changing or mocking the geometry assertions.
typedef struct {
  double startupDeadline;
  double observationDeadline;
} WindowDisplayReadinessBudget;

static inline WindowDisplayReadinessBudget windowDisplayReadinessBudget(
    double startupStartedAt, double observationStartedAt) {
  return (WindowDisplayReadinessBudget){
    .startupDeadline = startupStartedAt + 30,
    .observationDeadline = observationStartedAt + 5,
  };
}

static inline void windowDisplayPlacementCompleted(
    WindowDisplayReadinessBudget *budget, double now) {
  // A synchronous placement may consume the old observation deadline. Start
  // observation after it returns, without extending the total startup limit.
  double next = now + 5;
  budget->observationDeadline = next < budget->startupDeadline
    ? next : budget->startupDeadline;
}

static inline bool windowDisplayReadinessPending(
    const WindowDisplayReadinessBudget *budget, double now) {
  return now < budget->startupDeadline && now < budget->observationDeadline;
}
