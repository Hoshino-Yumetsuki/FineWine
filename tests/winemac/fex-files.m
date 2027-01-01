/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Use the real WSD reader, 0056 parsing/filters, filesystem and reply writer.
 * All UI objects are Foundation stand-ins; do not initialize NSApplication.
 */
#define main wsd_entry_point
#import "wsd.m"
#undef main
#include <assert.h>

static NSString *const root = @FW_FILE_ROOT;
static NSString *const shared = @FW_FILE_DOWNLOADS;
static NSString *const dataDir = @FW_FILE_ROOT "/Data";
static const uint64_t token = 0x890000017ull;
static const unsigned hwnd = 0x10042;
static NSString *drivePath, *downloadPath;

@interface FileWindow : NSObject
@property(getter=isVisible) BOOL visible;
@property(getter=isMiniaturized) BOOL miniaturized;
@property(weak) id delegate;
@property(weak) FileWindow *sheetParent;
@property(strong) FileWindow *attachedSheet;
@property(copy) void (^completion)(NSModalResponse);
@property BOOL enabled, hasDestructiveAction;
@property NSInteger indexOfSelectedItem;
@property(copy) NSIndexSet *selectedRowIndexes;
@property(copy) NSString *stringValue;
@end
@implementation FileWindow
- (void)center {}
- (void)setDataSource:(id)value {}
- (void)reloadData {}
- (void)deselectAll:(id)sender { self.selectedRowIndexes = [NSIndexSet indexSet]; }
- (void)makeKeyAndOrderFront:(id)sender { self.visible = YES; }
- (void)orderOut:(id)sender { self.visible = NO; }
- (void)beginSheet:(FileWindow *)child completionHandler:(void (^)(NSModalResponse))completion
{
    assert(!self.attachedSheet && child);
    self.attachedSheet = child;
    child.sheetParent = self;
    child.visible = YES;
    child.completion = completion;
}
- (void)endSheet:(FileWindow *)child returnCode:(NSModalResponse)code
{
    assert(child && child == self.attachedSheet);
    child.sheetParent = nil;
    self.attachedSheet = nil;
    child.visible = NO;
    child.completion(code);
}
@end

@interface Replacement : NSObject
@property(copy) NSString *messageText, *informativeText;
@property(strong) NSMutableArray<NSString *> *captions;
@property(strong) FileWindow *window;
@end
@implementation Replacement
- (id)addButtonWithTitle:(NSString *)value
{
    if (!self.captions) self.captions = [NSMutableArray array];
    [self.captions addObject:value];
    return [FileWindow new];
}
- (void)beginSheetModalForWindow:(FileWindow *)parent completionHandler:(void (^)(NSModalResponse))reply
{
    assert([self.messageText isEqualToString:@"指定文件已经存在。您要替换它吗？"]);
    assert([self.informativeText isEqualToString:@"Alpha.TXT"]);
    assert(([self.captions isEqualToArray:@[@"取消", @"替换"]]));
    self.window = [FileWindow new];
    [parent beginSheet:self.window completionHandler:reply];
}
@end

@interface FileRoot : WsdWindow
@end
@implementation FileRoot
- (void)destroy { assert(!self.window.attachedSheet); self.window = nil; }
@end

@interface FilesDouble : FWNativeFiles
@property(strong) FileWindow *window, *list;
@property(copy) void (^onRefresh)(FilesDouble *);
@end
static BOOL asynchronous;
@implementation FilesDouble
- (void)createPanel
{
    assert(!NSApp);
    self.window = [FileWindow new];
    self.list = [FileWindow new];
    panel = (id)self.window;
    table = (id)self.list;
    location = (id)[FileWindow new];
    if (flags & MACDRV_FILE_PANEL_SAVE) nameField = (id)[FileWindow new];
}
- (NSAlert *)newReplacementAlert { return (id)[Replacement new]; }
- (void)start
{
    if (asynchronous) { [super start]; return; }
    deadline = now_ns() + FW_FILE_TIMEOUT_MS * NSEC_PER_MSEC;
    FWFileMounts *roots = [FWFileMounts new];
    [self loaded:fw_file_list(roots, directory, flags & MACDRV_FILE_PANEL_HIDDEN) mounts:roots];
}
- (void)select:(NSArray *)names
{
    NSMutableIndexSet *selection = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < rows.count; i++) if ([names containsObject:rows[i].name]) [selection addIndex:i];
    assert(selection.count == names.count);
    self.list.selectedRowIndexes = selection;
    [self choose:nil];
}
- (NSArray *)names { return [rows valueForKey:@"name"]; }
- (NSString *)caption { return title; }
- (NSString *)action { return okLabel; }
- (NSString *)locationText { return location.stringValue; }
- (NSString *)previous { return history.lastObject; }
- (void)refresh
{
    [super refresh];
    if (self.onRefresh) self.onRefresh(self);
}
- (FWFileEntry *)item:(NSString *)name { return [self lookupEntry:name save:NO]; }
- (FWFileEntry *)lookupEntry:(NSString *)name save:(BOOL)save
{
    int fd = [self reopen];
    if (fd < 0) return nil;
    FWFileEntry *value = [self lookup:name inDirectory:fd save:save];
    close(fd);
    return value;
}
- (void)setFilter:(NSUInteger)index
{
    FileWindow *popup = [FileWindow new];
    popup.indexOfSelectedItem = index;
    [self filterChosen:(id)popup];
}
@end

@interface FileClient : WsdClient
@property BOOL blocked;
@property int peer;
@property(strong) FilesDouble *last;
@end
@implementation FileClient
- (instancetype)init
{
    if ((self = [super init])) {
        int pair[2];
        assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
        self.fd = pair[0];
        self.peer = pair[1];
        assert(!fcntl(self.peer, F_SETFL, O_NONBLOCK));
        self.inbuf = [NSMutableData data];
        self.outbuf = [NSMutableData data];
        self.windows = [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)flush { if (!self.blocked) [super flush]; }
- (FWNativeFiles *)newFileRequest:(const struct macdrv_file_panel_request *)request token:(uint64_t)ident
{
    self.last = [[FilesDouble alloc] initWithRequest:request client:self token:ident];
    return self.last;
}
- (void)addOwner
{
    FileRoot *w = [FileRoot new];
    w.surface = (struct fw_surface){731, hwnd, 1};
    w.client = self;
    w.windowId = 1;
    FileWindow *view = [FileWindow new];
    view.visible = YES;
    w.window = (id)view;
    self.windows[@1] = w;
}
- (void)begin:(NSMutableData *)body
{
    uint8_t raw[WSD_MAX_PAYLOAD + 1];
    assert(body.length <= WSD_MAX_PAYLOAD);
    memcpy(raw + 1, body.bytes, body.length);
    [self handle:FW_WSD_FILE_BEGIN data:raw + 1 len:(uint32_t)body.length];
    memset(raw, 0, sizeof(raw));
}
- (void)stop
{
    struct fw_file key = {token};
    [self handle:FW_WSD_FILE_END data:(const void *)&key len:sizeof(key)];
}
- (void)expect:(uint32_t)status filter:(unsigned)idx paths:(NSArray<NSString *> *)paths
{
    struct wsd_hdr hdr;
    assert(read(self.peer, &hdr, sizeof(hdr)) == sizeof(hdr));
    assert(hdr.type == FW_WSD_FILE_EVENT && hdr.len >= sizeof(struct fw_file_event) && hdr.len <= WSD_MAX_PAYLOAD);
    struct fw_file_event event;
    assert(read(self.peer, &event, sizeof(event)) == sizeof(event));
    assert(event.token == token && event.status == status && event.filter == idx);
    NSMutableData *expected = [NSMutableData data];
    for (NSString *guest in paths) {
        assert(fw_file_below(guest, root));
        [expected appendData:[guest dataUsingEncoding:NSUTF8StringEncoding]];
        [expected increaseLengthBy:1];
    }
    if (paths.count) [expected increaseLengthBy:1];
    assert(hdr.len == sizeof(event) + expected.length);
    if (expected.length) {
        uint8_t data[WSD_MAX_PAYLOAD];
        assert(read(self.peer, data, expected.length) == expected.length);
        assert(!memcmp(data, expected.bytes, expected.length));
    }
}
- (void)expect:(unsigned)code { [self expect:code filter:0 paths:nil]; }
- (void)silence { char b; assert(read(self.peer, &b, 1) < 0 && errno == EAGAIN); }
- (void)done { [self close]; assert(!self.nativeFiles.count); close(self.peer); }
@end

static uint32_t put(NSMutableData *data, NSString *string)
{
    if (!string) return 0;
    uint32_t offset = (uint32_t)data.length - sizeof(struct fw_file);
    [data appendData:[string dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
    [data increaseLengthBy:2];
    return offset;
}
static struct macdrv_file_panel_request *model(NSMutableData *data)
{
    return (void *)((uint8_t *)data.mutableBytes + sizeof(struct fw_file));
}
static NSMutableData *request(unsigned flags, NSString *path, NSString *file, NSArray<NSString *> *specs)
{
    struct fw_file key = {token};
    struct macdrv_file_panel_request r = {.flags = flags, .filter_count = (uint32_t)specs.count};
    NSMutableData *p = [NSMutableData dataWithBytes:&key length:sizeof(key)];
    [p increaseLengthBy:sizeof(r) + sizeof(struct macdrv_file_panel_filter) * specs.count];
    if (specs.count) r.filters = sizeof(r);
    for (unsigned i = 0; i < specs.count; ++i) {
        struct macdrv_file_panel_filter f;
        f.name = put(p, @"Type"); /* duplicate popup labels must retain separate indices */
        f.spec = put(p, specs[i]);
        ((struct macdrv_file_panel_filter *)(model(p) + 1))[i] = f;
    }
    r.title = put(p, @"Test");
    r.ok_label = put(p, @"&Choose");
    r.message = put(p, @"Fixture");
    r.directory = put(p, path);
    r.filename = put(p, file);
    r.default_ext = put(p, @"txt");
    r.size = (uint32_t)p.length - sizeof(key);
    *model(p) = r;
    return p;
}

static void checkLocalization(void)
{
    NSDictionary *strings = fw_file_strings(NSBundle.mainBundle);
    assert(strings.count == 13 && [strings[@"FW_FILE_UP"] isEqualToString:@"上一级"]);
    assert([strings[@"FW_FILE_BACK"] isEqualToString:@"后退"]);
    assert([strings[@"FW_FILE_TYPES"] isEqualToString:@"文件类型："]);
    assert([strings[@"FW_FILE_NAME"] isEqualToString:@"文件名："]);
    FileClient *c = [FileClient new];
    for (unsigned flags = 1; flags <= 4; flags <<= 1) {
        struct fw_file key = {token};
        struct macdrv_file_panel_request r = {.size = sizeof(r), .flags = flags};
        NSMutableData *msg = [NSMutableData dataWithBytes:&key length:sizeof(key)];
        [msg appendBytes:&r length:sizeof(r)];
        [c begin:msg]; [c expect:FW_FILE_SHOWN];
        assert([c.last.caption isEqualToString:flags == MACDRV_FILE_PANEL_SAVE ? @"另存为" :
                flags == MACDRV_FILE_PANEL_FILES ? @"打开文件" : @"选择文件夹"]);
        assert([c.last.action isEqualToString:flags == MACDRV_FILE_PANEL_SAVE ? @"保存" :
                flags == MACDRV_FILE_PANEL_FILES ? @"打开" : @"选择文件夹"]);
        [c stop];
    }
    [c begin:request(MACDRV_FILE_PANEL_FILES, shared, nil, @[])]; [c expect:FW_FILE_SHOWN];
    assert([c.last.caption isEqualToString:@"Test"] && [c.last.action isEqualToString:@"Choose"]);
    assert([c.last.locationText isEqualToString:@"下载"]);
    [c done];
}

static void invalidRequests(void)
{
    FileClient *c = [FileClient new];
    for (unsigned i = 0; i < 18; ++i) {
        NSMutableData *msg = request(MACDRV_FILE_PANEL_FILES, dataDir, nil, @[@"*.txt"]);
        struct macdrv_file_panel_request *r = model(msg);
        switch (i) {
        case 0: r->size--; break;
        case 1: r->flags = 0; break;
        case 2: r->flags |= 0x10000; break;
        case 3: r->flags |= MACDRV_FILE_PANEL_SAVE; break;
        case 4: r->flags |= MACDRV_FILE_PANEL_KEEP_ALIASES; break;
        case 5: r->flags |= MACDRV_FILE_PANEL_STRICT_TYPES; break;
        case 6: r->filter_count = UINT32_MAX; break;
        case 7: r->filter_index = 1; break;
        case 8: r->filters++; break;
        case 9: r->title = 1; break;
        case 10: r->directory = r->title; break;
        case 11: r->owner = hwnd; break;
        case 12: ((struct macdrv_file_panel_filter *)(r + 1))->spec = UINT32_MAX - 1; break;
        case 13: ((uint16_t *)((char *)r + r->message))[0] = 0xd800; break;
        case 14: ((uint16_t *)((char *)r + r->size))[-1] = 'x'; break;
        case 15: r->flags = MACDRV_FILE_PANEL_SAVE | MACDRV_FILE_PANEL_MULTIPLE; break;
        case 16: r->size++; [msg increaseLengthBy:1]; break;
        case 17: ((struct macdrv_file_panel_filter *)(r + 1))->spec = 0; break;
        }
        [c begin:msg]; [c expect:FW_FILE_FAILED];
        assert(!c.nativeFiles.count);
    }
    for (NSString *path in @[@"relative", @"/", @"/Users/user", @"/tmp", @"C:\\", @"/home/user/prefix/drive_c2",
          @FW_FILE_ROOT "/..", @FW_FILE_ROOT "//Data", @FW_FILE_ROOT "/Data/.", @FW_FILE_ROOT "/Data/out",
          @FW_FILE_ROOT "/Data/in", @FW_FILE_ROOT "/Data/file.txt", @FW_FILE_DOWNLOADS "/out",
          @FW_FILE_ROOT "/users/user/downloads", @FW_FILE_ROOT "/Data/../Data", drivePath]) {
        [c begin:request(MACDRV_FILE_PANEL_FILES, path, nil, @[])];
        [c expect:FW_FILE_FAILED];
        assert(!c.nativeFiles.count);
    }
    for (NSString *name in @[@"../x", @".\u200b", @"a/b", @"C:\\x", @"/a", @"..", @".", @"name:",
                              @"bad\tfile", @"LPT1.txt", @"NUL", @"con .txt", @"name.", @"name "]) {
        [c begin:request(MACDRV_FILE_PANEL_SAVE, dataDir, name, @[])];
        [c expect:FW_FILE_FAILED];
    }
    for (NSString *spec in @[@"README*", @"*.foo?", @"*.[ab]", @";  ;", @"../*", @"*.tar.gz"]) {
        [c begin:request(MACDRV_FILE_PANEL_SAVE, dataDir, nil, @[spec])];
        [c expect:FW_FILE_FAILED];
    }
    [c silence]; [c done];
}

static void mountsAndLists(void)
{
    FWFileMounts *m = [FWFileMounts new];
    assert(m.shared);
    FWFileFolder *listing = fw_file_list(m, dataDir, NO);
    NSArray *names = [listing.entries valueForKey:@"name"];
    assert(names.count == 4 && [names containsObject:@"Sub"] && [names containsObject:@"数据.log"]);
    assert([fw_file_list(m, dataDir, YES).entries count] == 5);
    assert(![[fw_file_list(m, @FW_FILE_ROOT "/users/user", YES).entries valueForKey:@"name"] containsObject:@"Downloads"]);
    NSArray *mapped = [fw_file_list(m, shared, NO).entries valueForKey:@"name"];
    assert(mapped.count == 2 && [mapped containsObject:@"OnlyHere.txt"]);
    assert(!fw_file_list(m, @FW_FILE_DOWNLOADS "/out", NO));
    unsetenv("FINEWINE_FEX_DOWNLOADS");
    FWFileMounts *private = [FWFileMounts new];
    assert(private && !private.shared && fw_file_list(private, shared, NO).entries.count == 0);
    assert(!fw_file_list(private, @FW_FILE_DOWNLOADS "/Sub", NO));
    for (NSString *bad in @[@"", @"rel", @"/", drivePath, [drivePath stringByAppendingString:@"/Data"],
                            [drivePath stringByAppendingString:@"/Data/out"], [drivePath stringByAppendingString:@"/../shared"]]) {
        setenv("FINEWINE_FEX_DOWNLOADS", bad.UTF8String, 1);
        assert(![FWFileMounts new]);
    }
    setenv("FINEWINE_FEX_DOWNLOADS", downloadPath.UTF8String, 1);
    assert(!chdir(getenv("TMPDIR")));
    assert(!mkdir("C/users/user/Downloads/local", 0700));
    assert(![FWFileMounts new] && !fw_file_list(m, shared, NO));
    assert(!rmdir("C/users/user/Downloads/local"));
    assert(!rename("C/users/user/Downloads", "C/users/user/stub"));
    assert(!symlink("stub", "C/users/user/Downloads"));
    assert(![FWFileMounts new] && !fw_file_list(m, shared, NO));
    assert(!unlink("C/users/user/Downloads") && !rename("C/users/user/stub", "C/users/user/Downloads"));
    assert(!rename("shared", "old") && !mkdir("shared", 0700));
    assert(!fw_file_list(m, shared, NO));
    assert(!rmdir("shared") && !rename("old", "shared"));
    unsetenv("FINEWINE_FEX_DRIVE_C");
    assert(![FWFileMounts new]);
    setenv("FINEWINE_FEX_DRIVE_C", [drivePath.stringByDeletingLastPathComponent stringByAppendingString:@"/linked"].UTF8String, 1);
    assert(![FWFileMounts new]);
    setenv("FINEWINE_FEX_DRIVE_C", drivePath.UTF8String, 1);
    assert(!rename("C", "original") && !mkdir("C", 0700));
    assert(!fw_file_list(m, root, NO));
    assert(!rmdir("C") && !rename("original", "C"));
}

static void openAndSave(void)
{
    FileClient *c = [FileClient new];
    unsigned open = MACDRV_FILE_PANEL_FILES | MACDRV_FILE_PANEL_MULTIPLE;
    [c begin:request(open, dataDir, nil, @[@"*.png", @"*.txt;*.LOG"])];
    [c expect:FW_FILE_SHOWN];
    assert(c.last.names.count == 2 && [c.last.names containsObject:@"image.png"]);
    [c.last setFilter:1];
    assert(c.last.names.count == 3 && ![c.last.names containsObject:@"image.png"]);
    NSArray *ordered = [c.last.names filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *s, NSDictionary *vars) {
        return ![s isEqualToString:@"Sub"];
    }]];
    [c.last select:ordered];
    [c expect:FW_FILE_CHOSEN filter:1 paths:@[[dataDir stringByAppendingFormat:@"/%@", ordered[0]],
                                             [dataDir stringByAppendingFormat:@"/%@", ordered[1]]]];
    assert(!c.nativeFiles.count && !c.last.window.visible);
    [c begin:request(MACDRV_FILE_PANEL_FOLDERS | MACDRV_FILE_PANEL_NO_NEW_FOLDER, shared, nil, @[])];
    [c expect:FW_FILE_SHOWN];
    assert(c.last.names.count == 1);
    [c.last select:@[@"Sub"]];
    [c expect:FW_FILE_CHOSEN filter:0 paths:@[@FW_FILE_DOWNLOADS "/Sub"]];
    [c begin:request(MACDRV_FILE_PANEL_FOLDERS, shared, nil, @[])];
    [c expect:FW_FILE_SHOWN];
    [c.last select:@[]];
    [c expect:FW_FILE_CHOSEN filter:0 paths:@[shared]];
    [c begin:request(MACDRV_FILE_PANEL_FILES, shared, nil, @[@"*.*"])];
    [c expect:FW_FILE_SHOWN];
    [c.last select:@[@"OnlyHere.txt"]];
    [c expect:FW_FILE_CHOSEN filter:0 paths:@[@FW_FILE_DOWNLOADS "/OnlyHere.txt"]];
    [c begin:request(MACDRV_FILE_PANEL_FILES, dataDir, nil, @[])];
    [c expect:FW_FILE_SHOWN];
    FWFileEntry *a = [c.last item:@"Alpha.TXT"], *b = [c.last item:@"image.png"];
    assert((a && b && ![c.last selection:@[a,b]] && ![c.last selection:@[]]));
    assert(!rename("C/Data/Alpha.TXT", "C/held") && !symlink("../../C-Sibling/Private.txt", "C/Data/Alpha.TXT"));
    assert(![c.last selection:@[a]]);
    assert(!unlink("C/Data/Alpha.TXT") && !rename("C/held", "C/Data/Alpha.TXT"));
    assert(!rename("C/Data", "C/Old") && !mkdir("C/Data", 0700));
    assert(![c.last selection:@[a]]);
    assert(!rmdir("C/Data") && !rename("C/Old", "C/Data"));
    [c stop]; [c silence];

    [c begin:request(MACDRV_FILE_PANEL_SAVE | MACDRV_FILE_PANEL_STRICT_TYPES, dataDir, @"Fresh", @[@"*.txt"])];
    [c expect:FW_FILE_SHOWN];
    assert(![c.last saveLeaf:@"bad.png"] && ![c.last saveLeaf:@"../bad"] && ![c.last saveLeaf:@"/bad"]);
    for (NSString *leaf in @[@"out", @"in", @"file.txt", @"dangling.txt", @"hard.txt", @"pipe"]) {
        assert(![c.last lookupEntry:leaf save:YES]);
    }
    [c.last chooseSave:@"Fresh"];
    [c expect:FW_FILE_CHOSEN filter:0 paths:@[@FW_FILE_ROOT "/Data/Fresh.txt"]];
    [c begin:request(MACDRV_FILE_PANEL_SAVE, @FW_FILE_DOWNLOADS "/Sub", nil, @[])];
    [c expect:FW_FILE_SHOWN];
    [c.last chooseSave:@"Fresh"];
    [c expect:FW_FILE_CHOSEN filter:0 paths:@[@FW_FILE_DOWNLOADS "/Sub/Fresh.txt"]];
    [c begin:request(MACDRV_FILE_PANEL_SAVE, dataDir, nil, @[])];
    [c expect:FW_FILE_SHOWN];
    [c.last chooseSave:@"Alpha.TXT"]; [c silence];
    FileWindow *panel = c.last.window;
    assert(panel.attachedSheet);
    [panel endSheet:panel.attachedSheet returnCode:NSAlertFirstButtonReturn];
    [c silence];
    [c.last chooseSave:@"Alpha.TXT"];
    assert(!rename("C/Data/Alpha.TXT", "C/held") && !symlink("../../C-Sibling/Private.txt", "C/Data/Alpha.TXT"));
    [panel endSheet:panel.attachedSheet returnCode:NSAlertSecondButtonReturn];
    [c expect:FW_FILE_CANCELLED];
    assert(!unlink("C/Data/Alpha.TXT") && !rename("C/held", "C/Data/Alpha.TXT"));
    [c begin:request(MACDRV_FILE_PANEL_SAVE, dataDir, nil, @[])];
    [c expect:FW_FILE_SHOWN];
    [c.last chooseSave:@"Alpha.TXT"];
    [c.last.window endSheet:c.last.window.attachedSheet returnCode:NSAlertSecondButtonReturn];
    [c expect:FW_FILE_CHOSEN filter:0 paths:@[@FW_FILE_ROOT "/Data/Alpha.TXT"]];
    [c done];
}

static void transport(void)
{
    FileClient *a = [FileClient new], *b = [FileClient new];
    [a addOwner]; [b addOwner];
    NSMutableData *msg = request(MACDRV_FILE_PANEL_FILES, dataDir, nil, @[]);
    model(msg)->owner = hwnd;
    struct wsd_hdr header = {FW_WSD_FILE_BEGIN, (uint32_t)msg.length};
    assert(write(a.peer, &header, sizeof(header)) == sizeof(header));
    [a readable]; [a silence];
    assert(write(a.peer, msg.bytes, msg.length) == msg.length);
    [a readable]; [a expect:FW_FILE_SHOWN];
    [b begin:msg]; [b expect:FW_FILE_SHOWN];
    assert(a.nativeFiles.count == 1 && b.nativeFiles.count == 1 && a.last.window.sheetParent != b.last.window.sheetParent);
    [a stop]; [a stop]; [a silence];
    assert(!a.nativeFiles.count && b.last.window.visible);
    [b.last cancel:nil]; [b expect:FW_FILE_CANCELLED];
    [a begin:msg]; [a expect:FW_FILE_SHOWN];
    [a begin:msg]; [a expect:FW_FILE_CANCELLED];
    assert(!a.nativeFiles.count);
    [a begin:msg]; [a expect:FW_FILE_SHOWN]; [a done];
    assert(!a.last.window.visible);
    close(b.fd); b.fd = -1;
    [b begin:msg];
    assert(b.dead && !b.nativeFiles.count && !b.last.window.visible);
    close(b.peer);
}

static void checkHistory(void)
{
    FileClient *c = [FileClient new];
    [c begin:request(MACDRV_FILE_PANEL_FILES, dataDir, nil, @[])];
    [c expect:FW_FILE_SHOWN];
    assert(!c.last.previous);
    __block unsigned step = 0;
    __weak FileClient *weakClient = c;
    c.last.onRefresh = ^(FilesDouble *item) {
        if (++step == 1) {
            assert([item.previous isEqualToString:dataDir]);
            assert([item.locationText isEqualToString:@"下载"]);
            [item goBack:nil];
        } else if (step == 2) {
            assert(!item.previous && [item.locationText isEqualToString:@"C:/Data"]);
            [item parentFolder:nil];
        } else {
            assert(step == 3 && [item.previous isEqualToString:dataDir]);
            assert([item.locationText isEqualToString:@"C:"]);
            item.onRefresh = nil;
            [weakClient stop]; [weakClient silence]; [weakClient done];
        }
    };
    [c.last downloads:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        assert(step == 3 && c.dead);
    });
}

static void delivery(void)
{
    FileClient *stuck = [FileClient new], *live = [FileClient new], *aborted = [FileClient new];
    stuck.blocked = YES;
    asynchronous = YES;
    NSMutableData *msg = request(MACDRV_FILE_PANEL_FILES, dataDir, nil, @[]);
    [stuck begin:msg]; [live begin:msg]; [aborted begin:msg]; [aborted stop];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (FW_FILE_TIMEOUT_MS + 300) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        assert(!stuck.nativeFiles.count && live.nativeFiles.count == 1 && !aborted.nativeFiles.count);
        [live expect:FW_FILE_SHOWN]; [live silence]; [aborted silence];
        stuck.blocked = NO; [stuck flush];
        [stuck expect:FW_FILE_SHOWN]; [stuck expect:FW_FILE_CANCELLED];
        [stuck silence];
        [stuck done]; [live done]; [aborted done];
        assert(!NSApp && !g_cursor_owner && !g_relative_global);
        puts("fex-files: PASS localization, confined C and Downloads, Unicode, filters, save confirmation, socket lifetime and delivery");
        exit(0);
    });
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        assert(!NSApp);
        if (argc == 2 && !strcmp(argv[1], "--expect-fallback")) {
            FileClient *c = [FileClient new];
            [c begin:request(MACDRV_FILE_PANEL_FILES, dataDir, nil, @[])];
            [c expect:FW_FILE_FAILED];
            assert(!c.nativeFiles.count && !c.last && !NSApp);
            [c done];
            puts("fex-files: PASS missing resource rejected before presentation");
            return 0;
        }
        assert(argc == 1);
        drivePath = [NSString stringWithUTF8String:getenv("FINEWINE_FEX_DRIVE_C")];
        downloadPath = [NSString stringWithUTF8String:getenv("FINEWINE_FEX_DOWNLOADS")];
        checkLocalization();
        mountsAndLists();
        invalidRequests();
        openAndSave();
        transport();
        checkHistory();
        delivery();
    }
    dispatch_main();
}
