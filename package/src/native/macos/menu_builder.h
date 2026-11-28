#pragma once

#import <Cocoa/Cocoa.h>
#include "../shared/accelerator_parser.h"

// Convert a key name string to an NSMenuItem key equivalent string.
// For single characters this is just the character itself. For special keys
// (arrows, function keys, etc.) it returns the appropriate Unicode character
// that NSMenuItem expects.
static NSString *keyEquivalentFromString(NSString *key) {
  if ([key length] == 1) {
    return key;
  }

  static NSDictionary *specialKeys = nil;
  if (!specialKeys) {
    specialKeys = @{
      @"return" : @"\r",
      @"enter" : @"\r",
      @"tab" : @"\t",
      @"escape" : [NSString stringWithFormat:@"%C", (unichar)0x1B],
      @"esc" : [NSString stringWithFormat:@"%C", (unichar)0x1B],
      @"space" : @" ",
      @"backspace" :
          [NSString stringWithFormat:@"%C", (unichar)NSBackspaceCharacter],
      @"delete" : [NSString stringWithFormat:@"%C", (unichar)NSDeleteCharacter],
      @"up" : [NSString stringWithFormat:@"%C", (unichar)NSUpArrowFunctionKey],
      @"down" :
          [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey],
      @"left" :
          [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey],
      @"right" :
          [NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey],
      @"home" : [NSString stringWithFormat:@"%C", (unichar)NSHomeFunctionKey],
      @"end" : [NSString stringWithFormat:@"%C", (unichar)NSEndFunctionKey],
      @"pageup" :
          [NSString stringWithFormat:@"%C", (unichar)NSPageUpFunctionKey],
      @"pagedown" :
          [NSString stringWithFormat:@"%C", (unichar)NSPageDownFunctionKey],
      @"f1" : [NSString stringWithFormat:@"%C", (unichar)NSF1FunctionKey],
      @"f2" : [NSString stringWithFormat:@"%C", (unichar)NSF2FunctionKey],
      @"f3" : [NSString stringWithFormat:@"%C", (unichar)NSF3FunctionKey],
      @"f4" : [NSString stringWithFormat:@"%C", (unichar)NSF4FunctionKey],
      @"f5" : [NSString stringWithFormat:@"%C", (unichar)NSF5FunctionKey],
      @"f6" : [NSString stringWithFormat:@"%C", (unichar)NSF6FunctionKey],
      @"f7" : [NSString stringWithFormat:@"%C", (unichar)NSF7FunctionKey],
      @"f8" : [NSString stringWithFormat:@"%C", (unichar)NSF8FunctionKey],
      @"f9" : [NSString stringWithFormat:@"%C", (unichar)NSF9FunctionKey],
      @"f10" : [NSString stringWithFormat:@"%C", (unichar)NSF10FunctionKey],
      @"f11" : [NSString stringWithFormat:@"%C", (unichar)NSF11FunctionKey],
      @"f12" : [NSString stringWithFormat:@"%C", (unichar)NSF12FunctionKey],
      @"f13" : [NSString stringWithFormat:@"%C", (unichar)NSF13FunctionKey],
      @"f14" : [NSString stringWithFormat:@"%C", (unichar)NSF14FunctionKey],
      @"f15" : [NSString stringWithFormat:@"%C", (unichar)NSF15FunctionKey],
      @"f16" : [NSString stringWithFormat:@"%C", (unichar)NSF16FunctionKey],
      @"f17" : [NSString stringWithFormat:@"%C", (unichar)NSF17FunctionKey],
      @"f18" : [NSString stringWithFormat:@"%C", (unichar)NSF18FunctionKey],
      @"f19" : [NSString stringWithFormat:@"%C", (unichar)NSF19FunctionKey],
      @"f20" : [NSString stringWithFormat:@"%C", (unichar)NSF20FunctionKey],
      @"plus" : @"+",
      @"minus" : @"-",
    };
  }

  NSString *equivalent = specialKeys[key];
  return equivalent ?: key;
}

// Convert shared AcceleratorParts to macOS NSEventModifierFlags.
// On macOS, CommandOrControl and Command both map to the Command key.
static NSEventModifierFlags
modifierFlagsFromAccelerator(const electrobun::AcceleratorParts &parts) {
  NSEventModifierFlags flags = 0;
  if (parts.commandOrControl || parts.command)
    flags |= NSEventModifierFlagCommand;
  if (parts.control)
    flags |= NSEventModifierFlagControl;
  if (parts.alt)
    flags |= NSEventModifierFlagOption;
  if (parts.shift)
    flags |= NSEventModifierFlagShift;
  return flags;
}

// Parse an Electron-style accelerator string into an NSMenuItem key equivalent
// and modifier mask. When the accelerator is a bare key with no modifiers
// (e.g. "s"), Command is used as the default modifier to match macOS
// conventions.
static void parseMenuAccelerator(NSString *accelerator,
                                 NSString **outKeyEquivalent,
                                 NSEventModifierFlags *outModifiers) {
  auto parts = electrobun::parseAccelerator([accelerator UTF8String]);

  *outModifiers = modifierFlagsFromAccelerator(parts);

  // Bare key like "s" with no modifier prefix — default to Command
  if (parts.isBareKey) {
    *outModifiers = NSEventModifierFlagCommand;
  }

  *outKeyEquivalent = keyEquivalentFromString(
      [NSString stringWithUTF8String:parts.key.c_str()]);
}

static NSMenu *electrobunCreateMenuFromConfig(NSArray *menuConfig, id target,
    NSDictionary<NSString *, NSString *> *roleMap) {
  NSMenu *menu = [[NSMenu alloc] init];
  [menu setAutoenablesItems:NO];

  for (NSDictionary *itemData in menuConfig) {
    NSString *type = itemData[@"type"];
    NSString *label = itemData[@"label"];
    NSString *action = itemData[@"action"];
    NSArray *submenuConfig = itemData[@"submenu"];
    NSString *role = itemData[@"role"];
    NSString *accelerator = itemData[@"accelerator"];
    NSNumber *modifierMask = itemData[@"modifierMask"];

    BOOL enabled = [itemData[@"enabled"] boolValue];
    BOOL checked = [itemData[@"checked"] boolValue];
    BOOL hidden = [itemData[@"hidden"] boolValue];
    NSString *tooltip = itemData[@"tooltip"];

    NSMenuItem *menuItem;
    if ([type isEqualToString:@"divider"]) {
      menuItem = [NSMenuItem separatorItem];
    } else {
      menuItem = [[NSMenuItem alloc] initWithTitle:label ?: @""
                                            action:@selector(menuItemClicked:)
                                     keyEquivalent:@""];
      menuItem.representedObject = action;
      if (submenuConfig) {
        // Submenus are containers, never commands. An action or target on a
        // parent makes AppKit dismiss the menu when the parent is clicked.
        menuItem.action = nil;
        menuItem.target = nil;
        menuItem.representedObject = nil;
      } else if (role) {
        // Look up the selector from the role map
        NSString *selectorName = roleMap[role];
        if (selectorName) {
          menuItem.action = NSSelectorFromString(selectorName);
        }
        if (!accelerator) {
          if ([role isEqualToString:@"undo"]) {
            menuItem.keyEquivalent = @"z";
            menuItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
          } else if ([role isEqualToString:@"redo"]) {
            menuItem.keyEquivalent = @"Z";
            menuItem.keyEquivalentModifierMask =
                NSEventModifierFlagCommand | NSEventModifierFlagShift;
          } else if ([role isEqualToString:@"cut"]) {
            menuItem.keyEquivalent = @"x";
            menuItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
          } else if ([role isEqualToString:@"copy"]) {
            menuItem.keyEquivalent = @"c";
            menuItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
          } else if ([role isEqualToString:@"paste"]) {
            menuItem.keyEquivalent = @"v";
            menuItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
          } else if ([role isEqualToString:@"pasteAndMatchStyle"]) {
            menuItem.keyEquivalent = @"V";
            menuItem.keyEquivalentModifierMask =
                NSEventModifierFlagCommand | NSEventModifierFlagOption;
          } else if ([role isEqualToString:@"delete"]) {
            menuItem.keyEquivalent =
                [NSString stringWithFormat:@"%c", (char)NSDeleteCharacter];
            menuItem.keyEquivalentModifierMask = 0;
          } else if ([role isEqualToString:@"selectAll"]) {
            menuItem.keyEquivalent = @"a";
            menuItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
          }
        }
      } else {
        menuItem.target = target;
      }
      if (accelerator && !submenuConfig) {
        if (modifierMask) {
          // Explicit modifierMask from JSON takes precedence
          menuItem.keyEquivalent = [accelerator lowercaseString];
          menuItem.keyEquivalentModifierMask =
              [modifierMask unsignedIntegerValue];
        } else {
          // Parse Electron-style accelerator (e.g. "CommandOrControl+T")
          NSString *keyEq = nil;
          NSEventModifierFlags modFlags = 0;
          parseMenuAccelerator(accelerator, &keyEq, &modFlags);
          menuItem.keyEquivalent = keyEq;
          menuItem.keyEquivalentModifierMask = modFlags;
        }
      }
      menuItem.enabled = enabled;
      menuItem.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
      menuItem.hidden = hidden;
      menuItem.toolTip = tooltip;
      if (submenuConfig) {
        NSMenu *submenu = electrobunCreateMenuFromConfig(submenuConfig, target, roleMap);
        // Starting from nil action/target lets AppKit install its own
        // submenuAction: and NSMenu target. Pre-filled application callbacks
        // prevent this native routing and dismiss the menu on a parent click.
        menuItem.submenu = submenu;
      }
    }
    [menu addItem:menuItem];
  }
  return menu;
}
