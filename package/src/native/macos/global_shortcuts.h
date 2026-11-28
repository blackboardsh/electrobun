#pragma once

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <cstdint>
#include <limits>
#include <string>
#include <unordered_map>
#include "../shared/accelerator_parser.h"
#include "main_thread.h"

namespace electrobun {

// Helper to get key code from key string
static unsigned short shortcutKeyCode(NSString *key) {
  // Map common key names to key codes
  static NSDictionary *keyMap = nil;
  if (!keyMap) {
    keyMap = @{
      // Letters
      @"a" : @(0x00),
      @"b" : @(0x0B),
      @"c" : @(0x08),
      @"d" : @(0x02),
      @"e" : @(0x0E),
      @"f" : @(0x03),
      @"g" : @(0x05),
      @"h" : @(0x04),
      @"i" : @(0x22),
      @"j" : @(0x26),
      @"k" : @(0x28),
      @"l" : @(0x25),
      @"m" : @(0x2E),
      @"n" : @(0x2D),
      @"o" : @(0x1F),
      @"p" : @(0x23),
      @"q" : @(0x0C),
      @"r" : @(0x0F),
      @"s" : @(0x01),
      @"t" : @(0x11),
      @"u" : @(0x20),
      @"v" : @(0x09),
      @"w" : @(0x0D),
      @"x" : @(0x07),
      @"y" : @(0x10),
      @"z" : @(0x06),
      // Numbers
      @"0" : @(0x1D),
      @"1" : @(0x12),
      @"2" : @(0x13),
      @"3" : @(0x14),
      @"4" : @(0x15),
      @"5" : @(0x17),
      @"6" : @(0x16),
      @"7" : @(0x1A),
      @"8" : @(0x1C),
      @"9" : @(0x19),
      // Function keys
      @"f1" : @(0x7A),
      @"f2" : @(0x78),
      @"f3" : @(0x63),
      @"f4" : @(0x76),
      @"f5" : @(0x60),
      @"f6" : @(0x61),
      @"f7" : @(0x62),
      @"f8" : @(0x64),
      @"f9" : @(0x65),
      @"f10" : @(0x6D),
      @"f11" : @(0x67),
      @"f12" : @(0x6F),
      @"f13" : @(0x69),
      @"f14" : @(0x6B),
      @"f15" : @(0x71),
      @"f16" : @(0x6A),
      @"f17" : @(0x40),
      @"f18" : @(0x4F),
      @"f19" : @(0x50),
      @"f20" : @(0x5A),
      // Special keys
      @"space" : @(0x31),
      @" " : @(0x31),
      @"return" : @(0x24),
      @"enter" : @(0x24),
      @"tab" : @(0x30),
      @"escape" : @(0x35),
      @"esc" : @(0x35),
      @"backspace" : @(0x33),
      @"delete" : @(0x33),
      @"up" : @(0x7E),
      @"down" : @(0x7D),
      @"left" : @(0x7B),
      @"right" : @(0x7C),
      @"home" : @(0x73),
      @"end" : @(0x77),
      @"pageup" : @(0x74),
      @"pagedown" : @(0x79),
      // Symbols
      @"-" : @(0x1B),
      @"=" : @(0x18),
      @"[" : @(0x21),
      @"]" : @(0x1E),
      @"\\" : @(0x2A),
      @";" : @(0x29),
      @"'" : @(0x27),
      @"," : @(0x2B),
      @"." : @(0x2F),
      @"/" : @(0x2C),
      @"`" : @(0x32),
    };
  }

  NSNumber *code = keyMap[key];
  return code ? [code unsignedShortValue] : 0xFFFF;
}


// Carbon registers a specific key combination with WindowServer. Unlike an
// NSEvent global monitor, this does not require Accessibility/Input Monitoring
// permission and reports collisions with another application's registration.
class MacGlobalShortcuts {
public:
  using Callback = void (*)(const char *);

  void setCallback(Callback callback) {
    runMacOSMainThread(^{
      if (!callback) clearOnMainThread();
      callback_ = callback;
    });
  }

  bool registerAccelerator(const char *accelerator) {
    if (!accelerator || !*accelerator) return false;
    const std::string name(accelerator);
    __block bool registered = false;
    runMacOSMainThread(^{
      if (!callback_ || registrations_.count(name)) return;
      const auto parts = parseAccelerator(name);
      const UInt32 key = shortcutKeyCode(
          [NSString stringWithUTF8String:parts.key.c_str()]);
      if (key == 0xFFFF || nextId_ == 0) return;
      UInt32 modifiers = 0;
      if (parts.commandOrControl || parts.command || parts.super) modifiers |= cmdKey;
      if (parts.control) modifiers |= controlKey;
      if (parts.alt) modifiers |= optionKey;
      if (parts.shift) modifiers |= shiftKey;

      // A different spelling of the same shortcut must not replace the first
      // registration (e.g. Command+K and Cmd+K).
      for (const auto &entry : registrations_) {
        if (entry.second.key == key && entry.second.modifiers == modifiers) return;
      }
      if (!handler_) {
        const EventTypeSpec eventType = {kEventClassKeyboard, kEventHotKeyPressed};
        if (InstallEventHandler(GetApplicationEventTarget(), handleEvent, 1,
                                &eventType, this, &handler_) != noErr) return;
      }
      const EventHotKeyID hotKeyId = {signature, nextId_++};
      EventHotKeyRef reference = nullptr;
      const OSStatus status = RegisterEventHotKey(
          key, modifiers, hotKeyId, GetApplicationEventTarget(), kEventHotKeyExclusive, &reference);
      if (status != noErr) {
        removeUnusedHandler();
        return;
      }
      registrations_.emplace(name, Registration{reference, hotKeyId.id, key, modifiers});
      registered = true;
    });
    return registered;
  }

  bool unregisterAccelerator(const char *accelerator) {
    if (!accelerator) return false;
    const std::string name(accelerator);
    __block bool removed = false;
    runMacOSMainThread(^{
      auto found = registrations_.find(name);
      if (found == registrations_.end()) return;
      if (UnregisterEventHotKey(found->second.reference) != noErr) return;
      registrations_.erase(found);
      removeUnusedHandler();
      removed = true;
    });
    return removed;
  }

  void clear() {
    runMacOSMainThread(^{ clearOnMainThread(); });
  }

  bool isRegistered(const char *accelerator) {
    if (!accelerator) return false;
    const std::string name(accelerator);
    __block bool registered = false;
    runMacOSMainThread(^{ registered = registrations_.count(name) != 0; });
    return registered;
  }

private:
  struct Registration {
    EventHotKeyRef reference;
    UInt32 id;
    UInt32 key;
    UInt32 modifiers;
  };
  static constexpr OSType signature = 0x4542474e; // EBGN
  std::unordered_map<std::string, Registration> registrations_;
  Callback callback_ = nullptr;
  EventHandlerRef handler_ = nullptr;
  UInt32 nextId_ = 1;

  void removeUnusedHandler() {
    if (registrations_.empty() && handler_) {
      RemoveEventHandler(handler_);
      handler_ = nullptr;
    }
  }

  void clearOnMainThread() {
    for (auto iterator = registrations_.begin(); iterator != registrations_.end();) {
      if (UnregisterEventHotKey(iterator->second.reference) == noErr)
        iterator = registrations_.erase(iterator);
      else
        ++iterator;
    }
    removeUnusedHandler();
  }

  static OSStatus handleEvent(EventHandlerCallRef, EventRef event, void *context) {
    auto *self = static_cast<MacGlobalShortcuts *>(context);
    EventHotKeyID hotKeyId{};
    if (GetEventClass(event) != kEventClassKeyboard ||
        GetEventKind(event) != kEventHotKeyPressed ||
        GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                          nullptr, sizeof(hotKeyId), nullptr, &hotKeyId) != noErr ||
        hotKeyId.signature != signature) return eventNotHandledErr;
    for (const auto &entry : self->registrations_) {
      if (entry.second.id != hotKeyId.id) continue;
      // The callback may unregister itself or clear every shortcut. Copy the
      // name before calling user code, and retain no iterators across the call.
      const std::string name = entry.first;
      auto callback = self->callback_;
      if (callback) callback(name.c_str());
      return noErr;
    }
    return eventNotHandledErr;
  }
};

} // namespace electrobun
