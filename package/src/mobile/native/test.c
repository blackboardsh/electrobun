#include <assert.h>
#include <string.h>
#include "mobile.h"
int main(int argc, char **argv) {
  assert(!strcmp(electrobun_mobile_dispatch("language"), argv[1]));
  assert(!strcmp(electrobun_mobile_dispatch("🐇"), "⚡"));
  assert(!strcmp(electrobun_mobile_dispatch("start"), "0"));
  assert(!strcmp(electrobun_mobile_dispatch("bump"), "1"));
  assert(!strcmp(electrobun_mobile_dispatch("pause"), "1"));
  assert(!strcmp(electrobun_mobile_dispatch("resume"), "1"));
  for (int i=0; i<300; i++) electrobun_mobile_dispatch("bump");
  assert(!strcmp(electrobun_mobile_dispatch("read"), "255"));
  assert(!strcmp(electrobun_mobile_dispatch("reset"), "0"));
}
