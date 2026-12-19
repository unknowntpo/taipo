// Spec 062 HX2: loaded into the host app by the UI test (DYLD_INSERT_LIBRARIES), or linked into a simulator build of
// the app and the keyboard (OTHER_LDFLAGS; docs/ios-keyboard-drive.md). Simulator only, never part of a released app.
// It writes, in order and with one clock, the text-input calls every UITextView and UITextField receives, the text
// and the marked range before and after each call, and every write of the keyboard to its document proxy.
// TAIPO_HOST_LOG names the file; without it, <process>.log in TAIPO_LOG_DIR (a build-time folder that must exist).
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <TargetConditionals.h>

// It records everything that is typed: only for the fixed test sentences in a simulator.
#if !TARGET_OS_SIMULATOR
#error "TextInputLog.m is built for the simulator only"
#endif

#ifndef TAIPO_LOG_DIR
#define TAIPO_LOG_DIR "/tmp/taipo-text-log"
#endif

static FILE *out;

static NSString *range(id<UITextInput> field, UITextRange *r) {
    if (!r) return @"nil";
    long at = [field offsetFromPosition:field.beginningOfDocument toPosition:r.start];
    return [NSString stringWithFormat:@"%ld+%ld", at, (long)[field offsetFromPosition:r.start toPosition:r.end]];
}

static NSString *state(id object) {
    if ([object conformsToProtocol:@protocol(UITextDocumentProxy)]) {
        id<UITextDocumentProxy> proxy = object;
        // By selector: the header says the identifier is never nil, the host may still have none.
        NSUUID *document = ((id (*)(id, SEL))objc_msgSend)(proxy, @selector(documentIdentifier));
        return [NSString stringWithFormat:@"context[%@|%@] selected[%@] hasText %d keyboard %ld return %ld document %@", proxy.documentContextBeforeInput,
                proxy.documentContextAfterInput, proxy.selectedText, proxy.hasText, (long)proxy.keyboardType,
                (long)proxy.returnKeyType, document.UUIDString];
    }
    if (![object isKindOfClass:UITextView.class] && ![object isKindOfClass:UITextField.class]) return @"";
    id<UITextInput> field = object;
    NSString *text = [object isKindOfClass:UITextView.class] ? ((UITextView *)object).textStorage.string : ((UITextField *)object).text;
    return [NSString stringWithFormat:@"text[%@] marked %@ selected %@", text, range(field, field.markedTextRange), range(field, field.selectedTextRange)];
}

static void line(id object, NSString *what, BOOL stack) {
    fprintf(out, "%.1f %s %p %s | %s\n", NSProcessInfo.processInfo.systemUptime * 1000, class_getName([object class]),
            (__bridge void *)object, what.UTF8String, state(object).UTF8String);
    if (stack) {
        NSArray<NSString *> *all = NSThread.callStackSymbols;
        for (NSString *frame in [all subarrayWithRange:NSMakeRange(MIN(2, all.count), MIN(22, all.count - MIN(2, all.count)))])
            fprintf(out, "      %s\n", frame.UTF8String);
    }
    fflush(out);
}

static void hook(Class cls, SEL sel, id (^make)(IMP)) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { fprintf(out, "no %s %s\n", cls ? class_getName(cls) : "class", sel_getName(sel)); return; }
    IMP now = imp_implementationWithBlock(make(method_getImplementation(m)));
    if (!class_addMethod(cls, sel, now, method_getTypeEncoding(m))) method_setImplementation(m, now);
}

#define AROUND(object, what, stack, call) do { NSString *w = (what); line(object, w, stack); call; line(object, [@"  done " stringByAppendingString:w], NO); } while (0)

static void hookWrites(Class cls, BOOL isField) {
    for (NSString *name in @[@"setMarkedText:selectedRange:", @"setAttributedMarkedText:selectedRange:"]) {
        if (!isField && [name hasPrefix:@"setAttributed"]) continue;
        SEL sel = NSSelectorFromString(name);
        hook(cls, sel, ^id(IMP old) { return (id)^(id s, id t, NSRange r) {
            NSString *text = [t isKindOfClass:NSAttributedString.class] ? [t string] : t;
            AROUND(s, ([NSString stringWithFormat:@"%@[%@]", [name componentsSeparatedByString:@":"][0], text]), NO,
                   ((void (*)(id, SEL, id, NSRange))old)(s, sel, t, r)); }; });
    }
    for (NSString *name in @[@"insertText:", @"setText:", @"setAttributedText:"]) {
        if (!isField && ![name isEqual:@"insertText:"]) continue;
        SEL sel = NSSelectorFromString(name);
        BOOL stack = ![name isEqual:@"insertText:"];
        hook(cls, sel, ^id(IMP old) { return (id)^(id s, id t) {
            NSString *text = [t isKindOfClass:NSAttributedString.class] ? [t string] : t;
            AROUND(s, ([NSString stringWithFormat:@"%@[%@]", name, text]), stack, ((void (*)(id, SEL, id))old)(s, sel, t)); }; });
    }
    for (NSString *name in @[@"unmarkText", @"deleteBackward"]) {
        SEL sel = NSSelectorFromString(name);
        BOOL stack = isField && [name isEqual:@"unmarkText"];
        hook(cls, sel, ^id(IMP old) { return (id)^(id s) { AROUND(s, name, stack, ((void (*)(id, SEL))old)(s, sel)); }; });
    }
}

static void hookField(Class cls) {
    hookWrites(cls, YES);
    SEL selected = @selector(setSelectedTextRange:);
    hook(cls, selected, ^id(IMP old) { return (id)^(id s, id r) {
        AROUND(s, ([@"setSelectedTextRange " stringByAppendingString:range(s, r)]), NO, ((void (*)(id, SEL, id))old)(s, selected, r)); }; });
    for (NSString *name in @[@"becomeFirstResponder", @"resignFirstResponder"]) {
        SEL sel = NSSelectorFromString(name);
        hook(cls, sel, ^id(IMP old) { return (id)^BOOL(id s) { line(s, name, NO); return ((BOOL (*)(id, SEL))old)(s, sel); }; });
    }
}

__attribute__((constructor)) static void start(void) {
    const char *path = getenv("TAIPO_HOST_LOG");
    NSString *file = path ? @(path) : [NSString stringWithFormat:@"%s/%@.log", TAIPO_LOG_DIR, NSProcessInfo.processInfo.processName];
    if (!(out = fopen(file.UTF8String, "a"))) return;
    hookField(UITextView.class);
    hookField(UITextField.class);
    hook(UITextView.class, @selector(setSelectedRange:), ^id(IMP old) { return (id)^(id s, NSRange r) {
        AROUND(s, ([@"setSelectedRange" stringByAppendingString:NSStringFromRange(r)]), NO, ((void (*)(id, SEL, NSRange))old)(s, @selector(setSelectedRange:), r)); }; });
    // Where UIKit changes the marked range itself, whatever the entry point was.
    for (NSString *name in @[@"unmarkText", @"_clearMarkedText", @"clearText"]) {
        SEL sel = NSSelectorFromString(name);
        hook(NSClassFromString(@"UITextInputController"), sel, ^id(IMP old) { return (id)^(id s) {
            line(s, [@"controller " stringByAppendingString:name], YES); ((void (*)(id, SEL))old)(s, sel); }; });
    }
    // The keyboard: the class of the proxy is private, so it is hooked when the first one is handed out.
    SEL proxy = @selector(textDocumentProxy);
    hook(UIInputViewController.class, proxy, ^id(IMP old) { return (id)^id(id s) {
        id p = ((id (*)(id, SEL))old)(s, proxy);
        static dispatch_once_t once;
        if (p) dispatch_once(&once, ^{ hookWrites([p class], NO); fprintf(out, "proxy class %s\n", class_getName([p class])); fflush(out); });
        return p; }; });
    for (NSString *name in @[@"textWillChange:", @"textDidChange:", @"selectionWillChange:", @"selectionDidChange:"]) {
        SEL sel = NSSelectorFromString(name);
        hook(UIInputViewController.class, sel, ^id(IMP old) { return (id)^(id s, id input) {
            line(((UIInputViewController *)s).textDocumentProxy, [@"keyboard told " stringByAppendingString:name], NO);
            ((void (*)(id, SEL, id))old)(s, sel, input); }; });
    }
    fprintf(out, "%.1f log started %s pid %d\n", NSProcessInfo.processInfo.systemUptime * 1000, NSProcessInfo.processInfo.processName.UTF8String, getpid());
    fflush(out);
}
