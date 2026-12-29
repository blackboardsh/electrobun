#pragma once
// Private to EBGPUViewController.mm. UIKit's document is a window over
// unconfirmed IME text only. Never copy the field, scrollback or secret into
// UIKit to answer a tokenizer query. The shared IME session owns the edit.
#import <UIKit/UIKit.h>
#include "engine.h"

@interface EBGPUPosition : UITextPosition
@property(nonatomic) NSUInteger index;
@property(nonatomic) NSObject *revision;
@end
@implementation EBGPUPosition
@end

@interface EBGPURange : UITextRange <NSCopying>
@property(nonatomic) EBGPUPosition *first, *last;
@end
@implementation EBGPURange
- (UITextPosition *)start { return self.first; }
- (UITextPosition *)end { return self.last; }
- (BOOL)isEmpty { return self.first.index == self.last.index; }
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

static BOOL ebBackward(UITextLayoutDirection direction) {
    return direction == UITextLayoutDirectionLeft || direction == UITextLayoutDirectionUp;
}

static BOOL ebScalarBoundary(NSString *s, NSUInteger i) {
    return !i || i == s.length || !CFStringIsSurrogateLowCharacter([s characterAtIndex:i]);
}

@interface EBGPUTextInput : UIView <UITextInput> {
@protected
    EBGPUHost *_host;
}
- (void)inputChanged;
- (void)syncComposition;
- (void)cancelComposition;
@end

@implementation EBGPUTextInput {
    uint64_t _focus;
    NSObject *_revision;
    NSString *_draft;
    NSRange _selection;
    UITextInputStringTokenizer *_tokenizer;
}
@synthesize inputDelegate = _inputDelegate, markedTextStyle = _markedTextStyle;

- (void)inputChanged {} // wakes the display link in EBGPUSurface

- (void)forgetMark {
    _draft = nil;
    _selection = NSMakeRange(0, 0);
    _revision = nil;
}

- (void)cancelComposition {
    if (!_draft) return;
    ebgpu_ime_edit(_host, _focus, EBGPU_IME_MARK, "", 0, 0);
    [self forgetMark];
    [self inputChanged];
}

// A focus change can happen outside UIKit without a change in keyboard
// traits. Invalidate *all* positions, including those for a collapsed caret.
- (void)syncComposition {
    uint64_t focus = ebgpu_ime_focus(_host);
    if (_focus == focus && (!_draft || ebgpu_ime_active(_host, focus))) return;
    id<UITextInputDelegate> delegate = self.inputDelegate;
    [delegate textWillChange:self];
    [delegate selectionWillChange:self];
    [self cancelComposition];
    _revision = nil;
    _focus = focus;
    [delegate selectionDidChange:self];
    [delegate textDidChange:self];
}

- (BOOL)resignFirstResponder {
    [self cancelComposition];
    return [super resignFirstResponder];
}

- (BOOL)hasText { return _host && ebgpu_keyboard(_host) != 0; }

- (void)setMarkedText:(NSString *)text selectedRange:(NSRange)selection {
    if (!text.length || text.length > 65536 || !_focus || ebgpu_ime_focus(_host) != _focus) {
        [self cancelComposition];
        return;
    }
    const char *bytes = text.UTF8String;
    if (!bytes || strlen(bytes) != [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) {
        [self cancelComposition];
        return;
    }
    NSUInteger start = MIN(text.length, selection.location);
    NSUInteger end = start + MIN(text.length - start, selection.length);
    if (!ebScalarBoundary(text, start)) --start;
    if (!ebScalarBoundary(text, end)) --end;
    if (ebgpu_ime_edit(_host, _focus, EBGPU_IME_MARK, bytes, start, end - start)) {
        if (![_draft isEqualToString:text]) _revision = nil;
        _draft = [text copy];
        _selection = NSMakeRange(start, end - start);
    } else {
        [self forgetMark];
    }
    [self inputChanged];
}

- (void)setAttributedMarkedText:(NSAttributedString *)text selectedRange:(NSRange)selection {
    [self setMarkedText:text.string selectedRange:selection];
}

- (void)unmarkText {
    if (!_draft) return;
    ebgpu_ime_edit(_host, _focus, EBGPU_IME_CONFIRM, "", 0, 0);
    [self forgetMark];
    [self inputChanged];
}

- (void)deleteBackward {
    if (_draft) {
        NSRange deletion = _selection;
        if (!deletion.length) {
            if (!deletion.location) return;
            deletion = [_draft rangeOfComposedCharacterSequenceAtIndex:deletion.location - 1];
        }
        [self setMarkedText:[_draft stringByReplacingCharactersInRange:deletion withString:@""]
              selectedRange:NSMakeRange(deletion.location, 0)];
        return;
    }
    ebgpu_key(_host, "Backspace", "", 0);
    [self inputChanged];
}

- (void)insertText:(NSString *)text {
    const char *bytes = text.UTF8String;
    if (!bytes || strlen(bytes) != [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return;
    if (_draft) {
        ebgpu_ime_edit(_host, _focus, EBGPU_IME_COMMIT, bytes, 0, 0);
        [self forgetMark];
    } else if (!*bytes) {
        return;
    } else if ([text isEqualToString:@"\n"] || [text isEqualToString:@"\r"] || [text isEqualToString:@"\r\n"]) {
        ebgpu_key(_host, "Enter", "", 0);
    } else if ([text isEqualToString:@"\t"]) {
        ebgpu_key(_host, "Tab", "", 0);
    } else {
        ebgpu_key(_host, "", bytes, 0);
    }
    [self inputChanged];
}

- (EBGPUPosition *)positionAt:(NSUInteger)i {
    if (i > _draft.length || !ebScalarBoundary(_draft, i)) return nil;
    if (!_revision) _revision = [NSObject new];
    EBGPUPosition *pos = [EBGPUPosition new];
    pos.revision = _revision;
    pos.index = i;
    return pos;
}

- (NSUInteger)indexOf:(UITextPosition *)position {
    EBGPUPosition *pos = (EBGPUPosition *)position;
    if (!_revision || ![pos isKindOfClass:EBGPUPosition.class] || pos.revision != _revision ||
            pos.index > _draft.length || !_host ||
            (_draft ? !ebgpu_ime_active(_host, _focus) : ebgpu_ime_focus(_host) != _focus)) return NSNotFound;
    return pos.index;
}

- (UITextRange *)rangeAt:(NSRange)range {
    EBGPURange *value = [EBGPURange new];
    value.first = [self positionAt:range.location];
    value.last = [self positionAt:NSMaxRange(range)];
    return value;
}

- (NSRange)spanOf:(UITextRange *)range {
    NSUInteger a = [self indexOf:range.start], b = [self indexOf:range.end];
    if (a > b || b == NSNotFound) return NSMakeRange(NSNotFound, 0);
    return NSMakeRange(a, b - a);
}

- (NSString *)textInRange:(UITextRange *)range {
    NSRange r = [self spanOf:range];
    if (r.location == NSNotFound) return nil;
    return _draft ? [_draft substringWithRange:r] : @"";
}

- (void)replaceRange:(UITextRange *)range withText:(NSString *)text {
    NSRange r = [self spanOf:range];
    if (r.location == NSNotFound) return;
    if (r.length == _draft.length) {
        [self insertText:text];
    } else {
        [self setMarkedText:[_draft stringByReplacingCharactersInRange:r withString:text]
              selectedRange:NSMakeRange(r.location + text.length, 0)];
    }
}

- (UITextRange *)markedTextRange {
    return _draft && ebgpu_ime_active(_host, _focus) ? [self rangeAt:NSMakeRange(0, _draft.length)] : nil;
}
- (UITextRange *)selectedTextRange { return [self rangeAt:_selection]; }
- (void)setSelectedTextRange:(UITextRange *)range {
    if (!_draft || !range) return;
    NSRange r = [self spanOf:range];
    if (r.location != NSNotFound && !NSEqualRanges(r, _selection))
        [self setMarkedText:_draft selectedRange:r];
}
- (UITextPosition *)beginningOfDocument { return [self positionAt:0]; }
- (UITextPosition *)endOfDocument { return [self positionAt:_draft.length]; }
- (id<UITextInputTokenizer>)tokenizer {
    if (!_tokenizer) _tokenizer = [[UITextInputStringTokenizer alloc] initWithTextInput:self];
    return _tokenizer;
}

- (UITextRange *)textRangeFromPosition:(UITextPosition *)from toPosition:(UITextPosition *)to {
    NSUInteger a = [self indexOf:from], b = [self indexOf:to];
    if (a == NSNotFound || b == NSNotFound) return nil;
    return [self rangeAt:NSMakeRange(MIN(a,b), MAX(a,b) - MIN(a,b))];
}
- (UITextPosition *)positionFromPosition:(UITextPosition *)pos offset:(NSInteger)offset {
    NSInteger i = [self indexOf:pos];
    if (i == NSNotFound || offset < -i || offset > (NSInteger)_draft.length - i) return nil;
    return [self positionAt:i + offset];
}
- (UITextPosition *)positionFromPosition:(UITextPosition *)pos inDirection:(UITextLayoutDirection)d offset:(NSInteger)offset {
    return offset == NSIntegerMin ? nil : [self positionFromPosition:pos offset:ebBackward(d) ? -offset : offset];
}
- (NSInteger)offsetFromPosition:(UITextPosition *)a toPosition:(UITextPosition *)b {
    NSInteger start = [self indexOf:a], end = [self indexOf:b];
    return start == NSNotFound || end == NSNotFound ? 0 : end - start;
}
- (NSComparisonResult)comparePosition:(UITextPosition *)a toPosition:(UITextPosition *)b {
    NSInteger delta = [self offsetFromPosition:a toPosition:b];
    return delta == 0 ? NSOrderedSame : delta > 0 ? NSOrderedAscending : NSOrderedDescending;
}
- (UITextPosition *)positionWithinRange:(UITextRange *)range farthestInDirection:(UITextLayoutDirection)d {
    if ([self spanOf:range].location == NSNotFound) return nil;
    return ebBackward(d) ? range.start : range.end;
}
- (UITextRange *)characterRangeByExtendingPosition:(UITextPosition *)pos inDirection:(UITextLayoutDirection)direction {
    NSUInteger i = [self indexOf:pos];
    if (i == NSNotFound) return nil;
    if (ebBackward(direction)) {
        if (!i) return nil;
        --i;
    }
    return i < _draft.length ? [self rangeAt:[_draft rangeOfComposedCharacterSequenceAtIndex:i]] : nil;
}
- (NSWritingDirection)baseWritingDirectionForPosition:(UITextPosition *)position inDirection:(UITextStorageDirection)direction {
    return NSWritingDirectionNatural;
}
- (void)setBaseWritingDirection:(NSWritingDirection)direction forRange:(UITextRange *)range {}

// Selection and hit testing in committed content are handled by GPU UI.
// Give the candidate window the engine caret in logical view coordinates.
- (CGRect)caretRectForPosition:(UITextPosition *)position {
    double r[4];
    if (!ebgpu_ime_caret(_host, r)) return CGRectZero;
    return CGRectMake(r[0], r[1], MAX(1, r[2]), r[3]);
}
- (CGRect)firstRectForRange:(UITextRange *)range { return [self caretRectForPosition:range.start]; }
- (NSArray<UITextSelectionRect *> *)selectionRectsForRange:(UITextRange *)range { return @[]; }
- (UITextPosition *)closestPositionToPoint:(CGPoint)point { return self.selectedTextRange.end; }
- (UITextPosition *)closestPositionToPoint:(CGPoint)point withinRange:(UITextRange *)range {
    NSRange r = [self spanOf:range];
    if (r.location == NSNotFound) return nil;
    return [self positionAt:MIN(NSMaxRange(r), MAX(r.location, NSMaxRange(_selection)))];
}
- (UITextRange *)characterRangeAtPoint:(CGPoint)point {
    return [self characterRangeByExtendingPosition:self.selectedTextRange.end inDirection:UITextLayoutDirectionLeft];
}
@end
