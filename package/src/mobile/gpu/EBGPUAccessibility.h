#pragma once
// Private to EBGPUViewController.mm. One element per visible semantic control,
// never one view per DOM node. All positions are in the surface's local points.
#import <UIKit/UIKit.h>
#include "engine.h"
#include <cmath>
#include <cstring>

@class EBGPUAXElement;
@protocol EBGPUAXHost
- (BOOL)performAX:(EBGPUAXElement *)element action:(uint8_t)action;
- (BOOL)scrollAX:(EBGPUAXElement *)element direction:(UIAccessibilityScrollDirection)direction;
@end

@interface EBGPUAXElement : UIAccessibilityElement
@property(nonatomic) uint32_t node;
@property(nonatomic) uint8_t role;
@property(nonatomic) BOOL editable, pressable;
@end

@implementation EBGPUAXElement
- (BOOL)accessibilityActivate {
    if (!_editable && !_pressable) return NO;
    return [(id<EBGPUAXHost>)self.accessibilityContainer performAX:self
        action:_editable ? EBGPU_AX_FOCUS : EBGPU_AX_PRESS];
}
- (void)accessibilityIncrement {
    if (self.accessibilityTraits & UIAccessibilityTraitAdjustable)
        [(id<EBGPUAXHost>)self.accessibilityContainer performAX:self action:EBGPU_AX_INCREMENT];
}
- (void)accessibilityDecrement {
    if (self.accessibilityTraits & UIAccessibilityTraitAdjustable)
        [(id<EBGPUAXHost>)self.accessibilityContainer performAX:self action:EBGPU_AX_DECREMENT];
}
- (BOOL)accessibilityScroll:(UIAccessibilityScrollDirection)direction {
    return [(id<EBGPUAXHost>)self.accessibilityContainer scrollAX:self direction:direction];
}
@end

namespace EBGPUAX {
// ui-core/src/a11y.zig record(). Numeric roles are also the desktop/browser ABI.
enum Role : uint8_t {
    Button=1, Link=2, Checkbox=3, Radio=4, TextField=5, TextArea=6,
    StaticText=7, Heading=8, Image=9, Slider=12, Progress=13, ComboBox=14,
    Tab=15, MenuItem=19, Switch=20, Status=29, Alert=30,
};
enum State : uint16_t {
    Disabled=2, Checked=4, Mixed=8, Expanded=16, Collapsed=32, Selected=64,
    ReadOnly=256, Focusable=512, Toggle=1024, Protected=2048,
};
struct Record {
    uint32_t id, parent;
    uint8_t role, level;
    uint16_t state;
    float x,y,w,h,min,max,now;
};
static_assert(sizeof(Record)==40);

struct Reader {
    const uint8_t *pos;
    size_t left;
    template<class T> bool read(T &value) {
        if (left < sizeof(T)) return false;
        memcpy(&value, pos, sizeof(T));
        pos += sizeof(T);
        left -= sizeof(T);
        return true;
    }
    bool string(NSString *__strong &out, bool redact = false) {
        uint32_t size;
        if (!read(size) || size > left) return false;
        if (size && !redact)
            out = [[NSString alloc] initWithBytes:pos length:size encoding:NSUTF8StringEncoding];
        pos += size;
        left -= size;
        return true;
    }
};

static BOOL configure(EBGPUAXElement *el, Record r, NSString *name, NSString *value,
                      NSString *hint, CGRect frame) {
    const bool disabled = r.state & Disabled, readonly = r.state & ReadOnly;
    const bool field = r.role==TextField || r.role==TextArea;
    const bool toggle = r.role==Checkbox || r.role==Switch || (r.state & Toggle);
    UIAccessibilityTraits traits = UIAccessibilityTraitNone;
    switch (r.role) {
        case Button: case Checkbox: case Radio: case Switch: case ComboBox:
        case Tab: case MenuItem: traits = UIAccessibilityTraitButton; break;
        case Link: traits = UIAccessibilityTraitLink; break;
        case StaticText: case Alert: case Status: traits = UIAccessibilityTraitStaticText; break;
        case Heading: traits = UIAccessibilityTraitHeader; break;
        case Image: traits = UIAccessibilityTraitImage; break;
        case Slider: if (!readonly) traits = UIAccessibilityTraitAdjustable; break;
        case Progress: traits = UIAccessibilityTraitUpdatesFrequently; break;
        case TextField: case TextArea: break;
        default:
            // A group's text is already present on its children.
            if (!(r.state & Focusable)) return NO;
            traits = UIAccessibilityTraitButton;
    }
    if (!name.length && !field && !value.length && !(r.state & Focusable)) return NO;
    if (disabled) traits |= UIAccessibilityTraitNotEnabled;
    if ((r.state & Selected) || (r.role==Radio && (r.state & Checked)))
        traits |= UIAccessibilityTraitSelected;
    if (toggle) {
        if (@available(iOS 17.0, *)) traits |= UIAccessibilityTraitToggleButton;
        value = (r.state & Mixed) ? @"Mixed" : (r.state & Checked) ? @"On" : @"Off";
    } else if ((r.role==Slider || r.role==Progress) && !value.length) {
        value = r.role==Progress && r.max>r.min
            ? [NSString stringWithFormat:@"%.0f%%",100.0*(r.now-r.min)/(r.max-r.min)]
            : [@(r.now) stringValue];
    } else if (!value.length && (r.state & (Collapsed|Expanded))) {
        value = r.state & Expanded ? @"Expanded" : @"Collapsed";
    }
    if (r.state & Protected) value = nil;
    if (field && !hint.length && !readonly)
        hint = r.state & Protected ? @"Secure text field" : @"Text field";
    el.node = r.id;
    el.role = r.role;
    el.editable = field && !readonly;
    el.pressable = traits & (UIAccessibilityTraitButton | UIAccessibilityTraitLink);
    el.isAccessibilityElement = YES;
    el.accessibilityTraits = traits;
    el.accessibilityLabel = name;
    el.accessibilityValue = value;
    el.accessibilityHint = hint;
    el.accessibilityFrameInContainerSpace = frame;
    return YES;
}
} // namespace EBGPUAX

@interface EBGPUAXMirror : NSObject
@property(nonatomic,readonly) NSArray<EBGPUAXElement *> *elements;
@property(nonatomic,readonly) NSDictionary<NSNumber *, EBGPUAXElement *> *nodes;
- (void)read:(EBGPUHost *)host forView:(UIView *)view announce:(BOOL)announce;
@end

@implementation EBGPUAXMirror
- (void)read:(EBGPUHost *)host forView:(UIView *)view announce:(BOOL)announce {
    using namespace EBGPUAX;
    const uint8_t *bytes = nullptr;
    size_t length = ebgpu_accessibility_read(host, &bytes);
    if (!length) return;
    Reader reader{bytes,length};
    uint32_t count;
    bool valid = bytes && reader.read(count) && count <= reader.left/(sizeof(Record)+12);
    NSMutableArray *ordered = [NSMutableArray array];
    NSMutableDictionary *live = [NSMutableDictionary dictionary];
    for (uint32_t i=0; valid && i<count; ++i) {
        Record r;
        NSString *name=nil, *value=nil, *hint=nil;
        valid = reader.read(r) && reader.string(name) && reader.string(value,r.state & Protected)
                && reader.string(hint);
        if (!valid) break;
        if (!std::isfinite(r.x) || !std::isfinite(r.y) || !std::isfinite(r.w) ||
            !std::isfinite(r.h) || r.w<=0 || r.h<=0) continue;
        CGRect frame = CGRectIntersection(view.bounds,CGRectMake(r.x,r.y,r.w,r.h));
        if (CGRectIsEmpty(frame)) continue;
        NSNumber *key = @(r.id);
        EBGPUAXElement *item = _nodes[key];
        if (!item || item.role != r.role)
            item = [[EBGPUAXElement alloc] initWithAccessibilityContainer:view];
        if (!configure(item,r,name,value,hint,frame)) continue;
        live[key] = item;
        [ordered addObject:item];
    }
    if (!valid || reader.left) {
        [ordered removeAllObjects];
        [live removeAllObjects];
    }
    // Generational node IDs preserve the user's position on reflows. Old
    // references (including a retained system focus) cannot activate new UI.
    BOOL changed = _elements && ![_elements isEqualToArray:ordered];
    for (EBGPUAXElement *old in _elements)
        if (live[@(old.node)] != old) old.accessibilityContainer = nil;
    _nodes = live;
    _elements = ordered;
    if (changed && announce) UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, nil);
}
@end
