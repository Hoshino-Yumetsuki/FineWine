/* SPDX-License-Identifier: LGPL-2.1-or-later
 * The macOS open/save browser has no root-directory boundary. Its save
 * delegate is consulted only after navigation. Use an AppKit sheet with a
 * directory table instead: only guest names enter the UI or leave WSD.
 * The host never opens a file for writing, creates a directory, follows a
 * Finder alias, imports a file or publishes a URL to Recent Documents.
 */
#pragma once
#import <Cocoa/Cocoa.h>
#include <dirent.h>
#include <fnmatch.h>
#include "finewine-file.h"
#include "FineWineFileFilters.inc"

/* WSD's signed Localizable.strings is generated from Wine PO catalogs.
 * No English fallback, formatting of translations, or guest-provided keys.
 * A missing or partial resource set falls back to Wine before SHOWN. */
static NSDictionary<NSString *, NSString *> *fw_file_strings(NSBundle *bundle)
{
    NSMutableDictionary *strings = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"FW_FILE_OPEN", @"FW_FILE_OPEN_TITLE", @"FW_FILE_SAVE", @"FW_FILE_SAVE_AS",
                            @"FW_FILE_SELECT_FOLDER", @"FW_FILE_CANCEL", @"FW_FILE_BACK", @"FW_FILE_UP",
                            @"FW_FILE_DOWNLOADS", @"FW_FILE_NAME", @"FW_FILE_TYPES", @"FW_FILE_REPLACE",
                            @"FW_FILE_OVERWRITE"]) {
        NSString *value = [bundle localizedStringForKey:key value:nil table:nil];
        if (![value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ||
            [value isEqualToString:key] || [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
            return nil;
        strings[key] = value;
    }
    return [strings copy];
}

static BOOL fw_file_leaf(NSString *name)
{
    if (!name.length || name.length > 255 || [name hasSuffix:@"."] || [name hasSuffix:@" "] ||
        [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"]].location != NSNotFound ||
        !name.UTF8String || strlen(name.UTF8String) > NAME_MAX) return NO;
    /* Wine must not reinterpret a selected regular file as a DOS device. */
    NSString *base = [[[name componentsSeparatedByString:@"."].firstObject
                       stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] uppercaseString];
    if ([@[@"CON", @"PRN", @"AUX", @"NUL", @"CONIN$", @"CONOUT$", @"CLOCK$"] containsObject:base]) return NO;
    if (base.length == 4 && ([base hasPrefix:@"LPT"] || [base hasPrefix:@"COM"]) &&
        [@"0123456789¹²³" containsString:[base substringFromIndex:3]]) return NO;
    return YES;
}

static BOOL fw_file_same(struct stat a, struct stat b)
{
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && (a.st_mode & S_IFMT) == (b.st_mode & S_IFMT);
}

static BOOL fw_file_below(NSString *path, NSString *root)
{
    return [path isEqualToString:root] || [path hasPrefix:[root stringByAppendingString:@"/"]];
}

/* Never normalize '..' away or ask the system to resolve an untrusted path. */
static int fw_file_root(NSString *path, struct stat *identity)
{
    if (![path hasPrefix:@"/"] || path.length < 2) return -1;
    for (NSString *part in [[path substringFromIndex:1] componentsSeparatedByString:@"/"])
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) return -1;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (fd < 0) return -1;
    if (fstat(fd, identity) || identity->st_uid != geteuid() || (identity->st_mode & 0022) ||
        (identity->st_flags & (SF_FIRMLINK | SF_DATALESS))) {
        close(fd);
        return -1;
    }
    return fd;
}

static int fw_file_descend(int fd, NSString *relative, dev_t volume)
{
    if (!relative.length) return fd;
    for (NSString *part in [relative componentsSeparatedByString:@"/"]) {
        struct stat before, after;
        int child = -1;
        if (fw_file_leaf(part) && !fstatat(fd, part.UTF8String, &before, AT_SYMLINK_NOFOLLOW) &&
            S_ISDIR(before.st_mode) && before.st_dev == volume && !(before.st_flags & (SF_FIRMLINK | SF_DATALESS)))
            child = openat(fd, part.UTF8String, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
        close(fd);
        if (child < 0) return -1;
        if (fstat(child, &after) || !fw_file_same(before, after)) { close(child); return -1; }
        fd = child;
    }
    return fd;
}

static BOOL fw_file_empty_mount(int drive, dev_t volume)
{
    int fd = fw_file_descend(drive, @"users/user/Downloads", volume);
    if (fd < 0) return NO;
    DIR *dir = fdopendir(fd);
    if (!dir) { close(fd); return NO; }
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(dir)))
        if (strcmp(entry->d_name, ".") && strcmp(entry->d_name, "..")) break;
    BOOL empty = !entry && !errno;
    closedir(dir);
    return empty;
}

@interface FWFileMounts : NSObject {
    NSString *drive, *downloads;
    struct stat driveID, downloadsID;
}
@property(readonly) BOOL shared;
- (int)openGuestDirectory:(NSString *)guest;
@end

@implementation FWFileMounts
- (instancetype)init
{
    if (!(self = [super init])) return nil;
    const char *c = getenv("FINEWINE_FEX_DRIVE_C"), *d = getenv("FINEWINE_FEX_DOWNLOADS");
    if (!c || !(drive = [NSString stringWithUTF8String:c])) return nil;
    int fd = fw_file_root(drive, &driveID);
    if (fd < 0) return nil;
    if (!d) { close(fd); return self; }
    if (!fw_file_empty_mount(fd, driveID.st_dev) || !(downloads = [NSString stringWithUTF8String:d])) return nil;
    NSString *a = drive.lowercaseString.precomposedStringWithCanonicalMapping;
    NSString *b = downloads.lowercaseString.precomposedStringWithCanonicalMapping;
    if (fw_file_below(a, b) || fw_file_below(b, a)) return nil;
    fd = fw_file_root(downloads, &downloadsID);
    if (fd < 0) return nil;
    close(fd);
    if (fw_file_same(driveID, downloadsID)) return nil;
    return self;
}

- (BOOL)shared { return downloads != nil; }

- (int)openGuestDirectory:(NSString *)guest
{
    if (!fw_file_below(guest, @FW_FILE_ROOT) || [guest hasSuffix:@"/"]) return -1;
    BOOL mapped = downloads && fw_file_below(guest, @FW_FILE_DOWNLOADS);
    /* Never reach the physical placeholder via case-insensitive APFS. */
    if (downloads && !mapped && fw_file_below(guest.lowercaseString, @FW_FILE_DOWNLOADS.lowercaseString)) return -1;
    NSString *root = mapped ? @FW_FILE_DOWNLOADS : @FW_FILE_ROOT;
    NSString *relative = guest.length == root.length ? @"" : [guest substringFromIndex:root.length + 1];
    struct stat current;
    int fd = fw_file_root(drive, &current);
    if (fd < 0) return -1;
    if (!fw_file_same(current, driveID)) { close(fd); return -1; }
    if (mapped) {
        if (!fw_file_empty_mount(fd, driveID.st_dev)) return -1;
        fd = fw_file_root(downloads, &current);
        if (fd < 0) return -1;
        if (!fw_file_same(current, downloadsID)) { close(fd); return -1; }
    }
    return fw_file_descend(fd, relative, current.st_dev);
}
@end

@interface FWFileEntry : NSObject
@property(copy) NSString *name;
@property struct stat info;
@end
@implementation FWFileEntry
@end

/* A leaf is checked with lstat semantics. No file contents or icons are read.
 * A missing leaf is permissible only for a new save in an existing folder. */
static FWFileEntry *fw_file_entry(int fd, NSString *name, dev_t volume, BOOL hidden, BOOL create)
{
    if (!fw_file_leaf(name) || (!hidden && [name hasPrefix:@"."])) return nil;
    struct stat st = {0};
    if (fstatat(fd, name.UTF8String, &st, AT_SYMLINK_NOFOLLOW)) {
        if (!create || errno != ENOENT) return nil;
        st = (struct stat){0};
    } else if (st.st_dev != volume || (st.st_flags & (SF_DATALESS | SF_FIRMLINK)) ||
               (!hidden && (st.st_flags & UF_HIDDEN)) ||
               !(S_ISDIR(st.st_mode) || (S_ISREG(st.st_mode) && st.st_nlink == 1))) return nil;
    FWFileEntry *item = [FWFileEntry new];
    item.name = name;
    item.info = st;
    return item;
}

@interface FWFileFolder : NSObject
@property(copy) NSString *guest;
@property struct stat info;
@property(copy) NSArray<FWFileEntry *> *entries;
@end
@implementation FWFileFolder
@end

static FWFileFolder *fw_file_list(FWFileMounts *mounts, NSString *guest, BOOL hidden)
{
    if (!mounts) return nil;
    int fd = [mounts openGuestDirectory:guest];
    if (fd < 0) return nil;
    struct stat dirInfo;
    if (fstat(fd, &dirInfo)) { close(fd); return nil; }
    DIR *dir = fdopendir(fd);
    if (!dir) { close(fd); return nil; }
    NSMutableArray *entries = [NSMutableArray array];
    BOOL shadow = mounts.shared && [guest caseInsensitiveCompare:@FW_FILE_ROOT "/users/user"] == NSOrderedSame;
    unsigned count = 0;
    for (;;) {
        errno = 0;
        struct dirent *e = readdir(dir);
        if (!e) { if (errno) entries = nil; break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (++count > 16384) { entries = nil; break; } /* don't publish a partial directory */
        @autoreleasepool {
            NSString *name = [NSString stringWithUTF8String:e->d_name];
            if (shadow && [name caseInsensitiveCompare:@"Downloads"] == NSOrderedSame) continue;
            FWFileEntry *item = fw_file_entry(dirfd(dir), name, dirInfo.st_dev, hidden, NO);
            if (item) [entries addObject:item];
        }
    }
    closedir(dir);
    if (!entries) return nil;
    FWFileFolder *result = [FWFileFolder new];
    result.guest = guest;
    result.info = dirInfo;
    result.entries = [entries sortedArrayUsingComparator:^NSComparisonResult(FWFileEntry *a, FWFileEntry *b) {
        if (!!S_ISDIR(a.info.st_mode) != !!S_ISDIR(b.info.st_mode))
            return S_ISDIR(a.info.st_mode) ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedStandardCompare:b.name];
    }];
    return result;
}

/* The packed strings must match the sequence of put_string calls in 0056.
 * A zero offset means absent; an invalid nonzero offset poisons the request. */
static NSString *fw_file_string(const struct macdrv_file_panel_request *r, uint32_t offset, uint32_t *next)
{
    if (!offset) return nil;
    if (!*next || offset != *next || offset >= r->size) { *next = 0; return nil; }
    const uint8_t *data = (const uint8_t *)r;
    BOOL high = NO;
    for (uint32_t pos = offset; pos < r->size; pos += 2) {
        unichar c = data[pos] | ((uint16_t)data[pos + 1] << 8);
        if (high != CFStringIsSurrogateLowCharacter(c)) break;
        high = CFStringIsSurrogateHighCharacter(c);
        if (c) continue;
        NSString *s = [[NSString alloc] initWithBytes:data + offset length:pos - offset
                                           encoding:NSUTF16LittleEndianStringEncoding];
        *next = s.length ? pos + 2 : 0;
        return s;
    }
    *next = 0;
    return nil;
}

@interface WsdClient (FineWineFiles)
- (FWNativeFiles *)newFileRequest:(const struct macdrv_file_panel_request *)request token:(uint64_t)identifier;
- (void)handleFiles:(uint32_t)type data:(const uint8_t *)bytes len:(uint32_t)length;
- (void)sendFiles:(uint32_t)status token:(uint64_t)token filter:(uint32_t)filter paths:(NSData *)paths;
@end

@interface FWNativeFiles : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate> {
    uint32_t flags;
    NSString *title, *message, *okLabel, *directory, *filename, *defaultExtension;
    NSArray<NSString *> *filterNames;
    NSArray<NSArray<NSString *> *> *filterPatterns;
    NSUInteger filterIndex;
    __weak WsdClient *client;
    __weak WsdWindow *owner;
    __weak NSWindow *parent;
    uint64_t token, cookie, deadline, shownThrough;
    BOOL shown, loading;
    FWFileMounts *mounts;
    FWFileFolder *folder;
    NSArray<FWFileEntry *> *rows;
    NSPanel *panel;
    NSTableView *table;
    NSTextField *location, *nameField;
    NSDictionary<NSString *, NSString *> *strings;
    NSMutableArray<NSString *> *history;
    NSButton *accept, *up, *back;
    NSAlert *overwrite;
}
- (instancetype)initWithRequest:(const struct macdrv_file_panel_request *)r
                         client:(WsdClient *)connection token:(uint64_t)identifier;
- (void)start;
- (void)end;
@end

@implementation FWNativeFiles
#include "FineWineFilePopup.inc"

- (instancetype)initWithRequest:(const struct macdrv_file_panel_request *)r
                         client:(WsdClient *)connection token:(uint64_t)identifier
{
    if (!(self = [super init])) return nil;
    const uint32_t openModes = MACDRV_FILE_PANEL_FILES | MACDRV_FILE_PANEL_FOLDERS;
    const uint32_t common = MACDRV_FILE_PANEL_HIDDEN | MACDRV_FILE_PANEL_NO_NEW_FOLDER;
    BOOL save = (r->flags & MACDRV_FILE_PANEL_SAVE) != 0;
    if (save ? (r->flags & ~(common | MACDRV_FILE_PANEL_SAVE | MACDRV_FILE_PANEL_STRICT_TYPES)) :
        (!(r->flags & openModes) || (r->flags & ~(common | openModes | MACDRV_FILE_PANEL_MULTIPLE)))) return nil;
    if (r->filter_count > 128 || r->filters != (r->filter_count ? sizeof(*r) : 0) ||
        r->filter_index >= MAX(r->filter_count, 1u)) return nil;
    uint32_t next = sizeof(*r) + r->filter_count * sizeof(struct macdrv_file_panel_filter);
    if (next > r->size) return nil;
    const struct macdrv_file_panel_filter *filters = (const void *)(r + 1);
    NSMutableArray *names = [NSMutableArray array], *specs = [NSMutableArray array];
    for (uint32_t i = 0; i < r->filter_count; ++i) {
        NSString *name = fw_file_string(r, filters[i].name, &next);
        NSString *spec = fw_file_string(r, filters[i].spec, &next);
        if (!spec || [spec rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
            [spec rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:[]"]].location != NSNotFound)
            return nil;
        NSArray *patterns = patterns_from_spec(spec);
        if (!patterns.count || (name && [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)) return nil;
        for (NSString *pattern in patterns) {
            if (pattern.length > 255) return nil;
            if (save && !patterns_match_everything(@[pattern]) && !fw_file_leaf(extension_of_pattern(pattern))) return nil;
        }
        [names addObject:name ?: spec];
        [specs addObject:patterns];
    }
    title = fw_file_string(r, r->title, &next);
    okLabel = fw_file_string(r, r->ok_label, &next);
    message = fw_file_string(r, r->message, &next);
    directory = fw_file_string(r, r->directory, &next) ?: @FW_FILE_ROOT;
    filename = fw_file_string(r, r->filename, &next);
    defaultExtension = fw_file_string(r, r->default_ext, &next);
    if (next != r->size || !fw_file_below(directory, @FW_FILE_ROOT) || (filename && !fw_file_leaf(filename)) ||
        (defaultExtension && (!fw_file_leaf(defaultExtension) || [defaultExtension containsString:@"."])) ||
        (okLabel && (![mac_label(okLabel) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ||
                     [okLabel rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound))) return nil;
    if (!(strings = fw_file_strings(NSBundle.mainBundle))) return nil;
    flags = r->flags;
    BOOL foldersOnly = !save && !(flags & MACDRV_FILE_PANEL_FILES);
    if (!title) title = strings[save ? @"FW_FILE_SAVE_AS" : foldersOnly ? @"FW_FILE_SELECT_FOLDER" : @"FW_FILE_OPEN_TITLE"];
    okLabel = okLabel ? mac_label(okLabel) : strings[save ? @"FW_FILE_SAVE" : foldersOnly ? @"FW_FILE_SELECT_FOLDER" : @"FW_FILE_OPEN"];
    history = [NSMutableArray array];
    filterIndex = r->filter_index;
    filterNames = [names copy];
    filterPatterns = [specs copy];
    client = connection;
    token = identifier;
    if (r->owner) {
        for (WsdWindow *w in connection.windows.allValues) {
            if (w.surface.root != r->owner) continue;
            if (owner || !w.surface.cookie || w.surface.slot != w.windowId || w.client != connection) return nil;
            owner = w;
            parent = w.window;
            cookie = w.surface.cookie;
        }
        if (!parent) return nil;
    }
    return self;
}

- (BOOL)validOwner
{
    WsdWindow *w = owner;
    return !cookie || (w && parent && w.client == client && w.window == parent && w.surface.cookie == cookie &&
                       client.windows[@(w.windowId)] == w && w.shown && !w.minimizedOut && !parent.miniaturized);
}

- (void)end
{
    WsdClient *c = client;
    if (!c) return;
    client = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    table.dataSource = nil;
    table.delegate = nil;
    panel.delegate = nil;
    if (panel && overwrite.window.sheetParent == panel) [panel endSheet:overwrite.window returnCode:NSModalResponseAbort];
    overwrite = nil;
    if (panel.sheetParent) [panel.sheetParent endSheet:panel returnCode:NSModalResponseAbort];
    [panel orderOut:nil];
    panel = nil;
    if (c.nativeFiles[@(token)] == self) [c.nativeFiles removeObjectForKey:@(token)];
}

- (void)finish:(NSData *)paths
{
    WsdClient *c = client;
    if (!c) return;
    if (!shown || c.progressBytesWritten < shownThrough || ![self validOwner]) paths = nil;
    uint32_t status = paths ? FW_FILE_CHOSEN : shown ? FW_FILE_CANCELLED : FW_FILE_FAILED;
    uint32_t selected = paths ? (uint32_t)filterIndex : 0;
    uint64_t identifier = token;
    [self end];
    if (!c.dead) [c sendFiles:status token:identifier filter:selected paths:paths];
}

- (void)cancel:(id)sender { [self finish:nil]; }
- (BOOL)windowShouldClose:(NSWindow *)sender { [self finish:nil]; return NO; }
- (void)windowWillClose:(NSNotification *)note { [self finish:nil]; }

- (NSString *)saveLeaf:(NSString *)name
{
    if (!fw_file_leaf(name)) return nil;
    NSArray *patterns = [self currentPatterns];
    if (!name.pathExtension.length) {
        NSString *ext = nil;
        for (NSString *part in patterns) if ((ext = extension_of_pattern(part))) break;
        if (!ext) ext = defaultExtension;
        if (ext.length) name = [name stringByAppendingFormat:@".%@", ext];
    }
    if (!fw_file_leaf(name) || ((flags & MACDRV_FILE_PANEL_STRICT_TYPES) && !fw_file_matches(name, patterns))) return nil;
    return name;
}

/* Reopen the exact snapshot directory. A selection never contains host paths
 * and can only be a leaf shown here, a proposed save name, or this folder. */
- (int)reopen
{
    if (!folder || !mounts) return -1;
    int fd = [mounts openGuestDirectory:folder.guest];
    struct stat st;
    if (fd < 0) return -1;
    if (fstat(fd, &st) || !fw_file_same(st, folder.info)) { close(fd); return -1; }
    return fd;
}

- (FWFileEntry *)lookup:(NSString *)leaf inDirectory:(int)fd save:(BOOL)save
{
    if (mounts.shared && [folder.guest caseInsensitiveCompare:@FW_FILE_ROOT "/users/user"] == NSOrderedSame &&
        [leaf caseInsensitiveCompare:@"Downloads"] == NSOrderedSame) return nil;
    return fw_file_entry(fd, leaf, folder.info.st_dev, flags & MACDRV_FILE_PANEL_HIDDEN, save);
}

- (NSData *)selection:(NSArray<FWFileEntry *> *)items
{
    BOOL save = (flags & MACDRV_FILE_PANEL_SAVE) != 0;
    if ((save && items.count != 1) || (!(flags & MACDRV_FILE_PANEL_MULTIPLE) && items.count > 1)) return nil;
    int fd = [self reopen];
    if (fd < 0) return nil;
    NSMutableData *paths = [NSMutableData data];
    @try {
        if (!items.count) {
            if (!(flags & MACDRV_FILE_PANEL_FOLDERS)) return nil;
            [paths appendData:[folder.guest dataUsingEncoding:NSUTF8StringEncoding]];
            [paths increaseLengthBy:1];
        }
        for (FWFileEntry *entry in items) {
            FWFileEntry *live = [self lookup:entry.name inDirectory:fd save:save];
            if (!live || !fw_file_same(entry.info, live.info)) return nil;
            if (save) {
                if (S_ISDIR(live.info.st_mode) || ![[self saveLeaf:entry.name] isEqualToString:entry.name]) return nil;
            } else if (S_ISDIR(live.info.st_mode)) {
                if (!(flags & MACDRV_FILE_PANEL_FOLDERS)) return nil;
            } else if (!(flags & MACDRV_FILE_PANEL_FILES) || !fw_file_matches(entry.name, [self currentPatterns])) return nil;
            NSString *path = [folder.guest stringByAppendingFormat:@"/%@", entry.name];
            NSData *value = [path dataUsingEncoding:NSUTF8StringEncoding];
            if (!value || paths.length + value.length + 2 > WSD_MAX_PAYLOAD - sizeof(struct fw_file_event)) return nil;
            [paths appendData:value];
            [paths increaseLengthBy:1];
        }
    } @finally { close(fd); }
    if (paths.length + 1 > WSD_MAX_PAYLOAD - sizeof(struct fw_file_event)) return nil;
    [paths increaseLengthBy:1];
    return paths;
}

- (NSAlert *)newReplacementAlert { return [NSAlert new]; }

- (void)chooseSave:(NSString *)value
{
    NSString *leaf = [self saveLeaf:value];
    if (!leaf) { NSBeep(); return; }
    int fd = [self reopen];
    if (fd < 0) { [self finish:nil]; return; }
    FWFileEntry *entry = [self lookup:leaf inDirectory:fd save:YES];
    close(fd);
    if (!entry || S_ISDIR(entry.info.st_mode)) { NSBeep(); return; }
    if (!entry.info.st_mode) { [self finish:[self selection:@[entry]]]; return; }

    /* Name and identity are frozen across confirmation, and checked once
     * more afterwards. Replace is never the keyboard default. */
    overwrite = [self newReplacementAlert];
    overwrite.messageText = strings[@"FW_FILE_OVERWRITE"];
    overwrite.informativeText = leaf;
    [overwrite addButtonWithTitle:strings[@"FW_FILE_CANCEL"]];
    [overwrite addButtonWithTitle:strings[@"FW_FILE_REPLACE"]].hasDestructiveAction = YES;
    __weak FWNativeFiles *weak = self;
    [overwrite beginSheetModalForWindow:panel completionHandler:^(NSModalResponse answer) {
        FWNativeFiles *item = weak;
        if (!item || !item->client || !item->overwrite) return;
        item->overwrite = nil;
        if (answer == NSAlertSecondButtonReturn) [item finish:[item selection:@[entry]]];
    }];
}

- (void)refresh
{
    NSMutableArray *visible = [NSMutableArray array];
    for (FWFileEntry *entry in folder.entries) {
        if (!S_ISDIR(entry.info.st_mode) && (!(flags & (MACDRV_FILE_PANEL_FILES | MACDRV_FILE_PANEL_SAVE)) ||
            !fw_file_matches(entry.name, [self currentPatterns]))) continue;
        [visible addObject:entry];
    }
    rows = [visible copy];
    [table deselectAll:nil];
    [table reloadData];
    BOOL shared = mounts.shared && fw_file_below(folder.guest, @FW_FILE_DOWNLOADS);
    NSString *prefix = shared ? strings[@"FW_FILE_DOWNLOADS"] : @"C:";
    NSUInteger offset = shared ? strlen(FW_FILE_DOWNLOADS) : strlen(FW_FILE_ROOT);
    location.stringValue = [prefix stringByAppendingString:[folder.guest substringFromIndex:offset]];
    back.enabled = history.count != 0;
    up.enabled = ![folder.guest isEqualToString:@FW_FILE_ROOT];
    accept.enabled = YES;
}

- (void)filterChosen:(NSPopUpButton *)sender
{
    if (!client || loading || overwrite || (NSUInteger)sender.indexOfSelectedItem >= filterPatterns.count) return;
    filterIndex = (NSUInteger)sender.indexOfSelectedItem;
    [self refresh];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)view { return rows.count; }
- (id)tableView:(NSTableView *)view objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row
{
    FWFileEntry *entry = rows[row];
    return S_ISDIR(entry.info.st_mode) ? [entry.name stringByAppendingString:@"/"] : entry.name;
}

- (void)tableViewSelectionDidChange:(NSNotification *)note
{
    if (!nameField || table.selectedRow < 0 || (NSUInteger)table.selectedRow >= rows.count) return;
    FWFileEntry *entry = rows[table.selectedRow];
    if (!S_ISDIR(entry.info.st_mode)) nameField.stringValue = entry.name;
}

- (void)showFolder:(NSString *)path back:(BOOL)goingBack
{
    if (loading || !client || overwrite || !path || [folder.guest isEqualToString:path]) return;
    if (goingBack) [history removeLastObject];
    else if (folder) {
        if (history.count == 64) [history removeObjectAtIndex:0];
        [history addObject:folder.guest];
    }
    loading = YES;
    accept.enabled = NO;
    table.enabled = NO;
    FWFileMounts *bindings = mounts;
    BOOL hidden = flags & MACDRV_FILE_PANEL_HIDDEN;
    __weak FWNativeFiles *weak = self;
    /* Keep directory enumeration and sorting off the display loop. */
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            FWFileMounts *roots = bindings ?: [FWFileMounts new];
            FWFileFolder *contents = roots ? fw_file_list(roots, path, hidden) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                FWNativeFiles *item = weak;
                if (!item || !item->client) return;
                [item loaded:contents mounts:roots];
            });
        }
    });
}

- (void)showFolder:(NSString *)path { [self showFolder:path back:NO]; }
- (void)goBack:(id)sender { [self showFolder:history.lastObject back:YES]; }
- (void)drive:(id)sender { [self showFolder:@FW_FILE_ROOT]; }
- (void)downloads:(id)sender { if (mounts.shared) [self showFolder:@FW_FILE_DOWNLOADS]; }
- (void)parentFolder:(id)sender
{
    if (![folder.guest isEqualToString:@FW_FILE_ROOT]) [self showFolder:folder.guest.stringByDeletingLastPathComponent];
}
- (void)enter:(id)sender
{
    if (!client || !shown || loading || overwrite || (NSUInteger)table.clickedRow >= rows.count) return;
    FWFileEntry *entry = rows[table.clickedRow];
    if (S_ISDIR(entry.info.st_mode)) [self showFolder:[folder.guest stringByAppendingFormat:@"/%@", entry.name]];
    else if (!(flags & MACDRV_FILE_PANEL_SAVE)) [self choose:sender];
}
- (void)choose:(id)sender
{
    if (!client || !shown || loading || overwrite || ![self validOwner]) return;
    NSMutableArray<FWFileEntry *> *selected = [NSMutableArray array];
    [table.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
        if (i < self->rows.count) [selected addObject:self->rows[i]];
    }];
    if (selected.count == 1 && S_ISDIR(selected.firstObject.info.st_mode) && !(flags & MACDRV_FILE_PANEL_FOLDERS)) {
        [self showFolder:[folder.guest stringByAppendingFormat:@"/%@", selected.firstObject.name]];
        return;
    }
    if (flags & MACDRV_FILE_PANEL_SAVE) { [self chooseSave:nameField.stringValue]; return; }
    NSData *paths = [self selection:selected];
    if (!paths) { NSBeep(); return; }
    [self finish:paths];
}

- (NSButton *)navigationButton:(NSString *)symbol label:(NSString *)label action:(SEL)action
{
    NSImage *image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:label];
    NSButton *button = image ? [NSButton buttonWithImage:image target:self action:action] :
                               [NSButton buttonWithTitle:label target:self action:action];
    button.toolTip = label;
    [button setAccessibilityLabel:label];
    return button;
}

- (void)createPanel
{
    BOOL save = (flags & MACDRV_FILE_PANEL_SAVE) != 0;
    panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 640, 438)
                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                        backing:NSBackingStoreBuffered defer:YES];
    panel.releasedWhenClosed = NO;
    panel.hidesOnDeactivate = NO;
    panel.delegate = self;
    panel.title = title;
    NSView *content = panel.contentView;
    CGFloat top = 422;
    if (message.length) {
        NSTextField *info = [NSTextField wrappingLabelWithString:message];
        info.frame = NSMakeRect(20, top - 38, 600, 38);
        info.toolTip = message;
        [content addSubview:info];
        top -= 44;
    }
    if (save) {
        NSTextField *label = [NSTextField labelWithString:strings[@"FW_FILE_NAME"]];
        CGFloat labelWidth = MIN(label.fittingSize.width, 164);
        label.frame = NSMakeRect(20, top - 25, labelWidth, 20);
        label.toolTip = label.stringValue;
        [content addSubview:label];
        nameField = [NSTextField textFieldWithString:filename ?: @""];
        nameField.frame = NSMakeRect(28 + labelWidth, top - 26, 592 - labelWidth, 24);
        nameField.placeholderString = strings[@"FW_FILE_SAVE_AS"];
        [nameField setAccessibilityLabel:label.stringValue];
        nameField.automaticTextCompletionEnabled = NO;
        [content addSubview:nameField];
        top -= 36;
    }
    back = [self navigationButton:@"chevron.backward" label:strings[@"FW_FILE_BACK"] action:@selector(goBack:)];
    up = [self navigationButton:@"arrow.up" label:strings[@"FW_FILE_UP"] action:@selector(parentFolder:)];
    NSButton *driveButton = [NSButton buttonWithTitle:@"C:" target:self action:@selector(drive:)];
    NSMutableArray *navigation = [NSMutableArray arrayWithObjects:back, up, driveButton, nil];
    if (mounts.shared)
        [navigation addObject:[NSButton buttonWithTitle:strings[@"FW_FILE_DOWNLOADS"] target:self action:@selector(downloads:)]];
    CGFloat left = 14;
    for (NSButton *item in navigation) {
        CGFloat width = MAX(38, MIN(item.fittingSize.width + 8, 132));
        item.frame = NSMakeRect(left, top - 28, width, 28);
        if (item.title.length) item.toolTip = item.title;
        [content addSubview:item];
        left += width;
    }
    left += 8;
    location = [NSTextField labelWithString:@""];
    location.lineBreakMode = NSLineBreakByTruncatingHead;
    location.frame = NSMakeRect(left, top - 23, 620 - left, 20);
    [content addSubview:location];
    NSView *types = [self accessoryView];
    CGFloat bottom = 58;
    if (types) {
        NSTextField *label = [NSTextField labelWithString:strings[@"FW_FILE_TYPES"]];
        CGFloat labelWidth = MIN(label.fittingSize.width, 148);
        label.frame = NSMakeRect(20, bottom + (types.frame.size.height - 20) / 2, labelWidth, 20);
        label.toolTip = label.stringValue;
        [content addSubview:label];
        [types.subviews.firstObject setAccessibilityLabel:label.stringValue];
        [types setFrameOrigin:NSMakePoint(8 + labelWidth, bottom)];
        [content addSubview:types];
        bottom += types.frame.size.height;
    }
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, bottom, 600, top - bottom - 36)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    table.headerView = nil;
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    column.editable = NO;
    column.width = scroll.contentSize.width;
    [table addTableColumn:column];
    table.allowsMultipleSelection = (flags & MACDRV_FILE_PANEL_MULTIPLE) != 0;
    table.usesAlternatingRowBackgroundColors = YES;
    table.rowHeight = 22;
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    table.doubleAction = @selector(enter:);
    scroll.documentView = table;
    [content addSubview:scroll];
    accept = [NSButton buttonWithTitle:okLabel target:self action:@selector(choose:)];
    accept.toolTip = okLabel;
    accept.keyEquivalent = @"\r";
    CGFloat width = MAX(98, MIN(290, accept.fittingSize.width + 16));
    accept.frame = NSMakeRect(626 - width, 13, width, 32);
    [content addSubview:accept];
    NSButton *cancel = [NSButton buttonWithTitle:strings[@"FW_FILE_CANCEL"] target:self action:@selector(cancel:)];
    cancel.keyEquivalent = @"\033";
    cancel.toolTip = cancel.title;
    CGFloat cancelWidth = MAX(96, MIN(268, cancel.fittingSize.width + 16));
    cancel.frame = NSMakeRect(624 - width - cancelWidth, 13, cancelWidth, 32);
    [content addSubview:cancel];
    panel.initialFirstResponder = nameField ?: (NSView *)table;
}

- (void)present
{
    [self createPanel];
    [self refresh];
    if (!panel || ![self validOwner]) { [self finish:nil]; return; }
    if (cookie) {
        if (parent.attachedSheet) { [self finish:nil]; return; }
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(cancel:)
                                                  name:NSWindowWillCloseNotification object:parent];
        __weak FWNativeFiles *weak = self;
        [parent beginSheet:panel completionHandler:^(NSModalResponse response) { [weak finish:nil]; }];
    } else {
        NSWindow *key = NSApp.keyWindow;
        if (key) {
            BOOL local = NO;
            for (WsdWindow *w in client.windows.allValues) if (w.window == key && w.shown) local = YES;
            if (!local || key.attachedSheet) { [self finish:nil]; return; }
            if (key.level > panel.level) panel.level = key.level;
        }
        [panel center];
        if (!g_ever_active && !NSApp.active) [NSApp activate];
        [panel makeKeyAndOrderFront:nil];
    }
}

- (void)loaded:(FWFileFolder *)contents mounts:(FWFileMounts *)roots
{
    if (!client) return;
    loading = NO;
    if (!contents || ![self validOwner]) { [self finish:nil]; return; }
    mounts = roots;
    folder = contents;
    @try {
        if (shown) {
            table.enabled = YES;
            [self refresh];
            return;
        }
        if (now_ns() < deadline && !NSApp.modalWindow && !g_cursor_menu_depth) [self present];
    } @catch (NSException *exception) {
        [self finish:nil];
        return;
    }
    [self acknowledge];
}

- (void)acknowledge
{
    if (!client || shown) return;
    if (panel && (!panel.visible || (cookie && !panel.sheetParent)) && now_ns() < deadline) {
        __weak FWNativeFiles *weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weak acknowledge]; });
        return;
    }
    if (!panel.visible || (cookie && panel.sheetParent != parent) || now_ns() >= deadline || ![self validOwner]) {
        [self finish:nil];
        return;
    }
    WsdClient *c = client;
    [c sendFiles:FW_FILE_SHOWN token:token filter:0 paths:nil];
    if (!client) return; /* a failed write already tore down the client */
    shownThrough = c.progressBytesWritten + c.outbuf.length;
    shown = YES;
    LOG("client %d: native file panel shown owned=%u save=%u", c.pid, (unsigned)!!cookie,
        (unsigned)!!(flags & MACDRV_FILE_PANEL_SAVE));
}

- (void)checkDelivery
{
    if (client && (!shown || client.progressBytesWritten < shownThrough)) [self finish:nil];
}

- (void)start
{
    uint64_t budget = FW_FILE_TIMEOUT_MS * NSEC_PER_MSEC;
    deadline = now_ns() + budget;
    __weak FWNativeFiles *weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, budget), dispatch_get_main_queue(), ^{ [weak checkDelivery]; });
    [self showFolder:directory];
}
@end

@implementation WsdClient (FineWineFiles)
- (FWNativeFiles *)newFileRequest:(const struct macdrv_file_panel_request *)request token:(uint64_t)identifier
{
    return [[FWNativeFiles alloc] initWithRequest:request client:self token:identifier];
}

- (void)sendFiles:(uint32_t)status token:(uint64_t)token filter:(uint32_t)filter paths:(NSData *)paths
{
    struct fw_file_event event = {token, status, filter};
    [self send:FW_WSD_FILE_EVENT payload:&event len:sizeof(event) extra:paths];
}

- (void)handleFiles:(uint32_t)type data:(const uint8_t *)bytes len:(uint32_t)length
{
    struct fw_file key;
    if (self.dead || !bytes || length < sizeof(key)) return;
    memcpy(&key, bytes, sizeof(key));
    NSNumber *slot = @(key.token);
    FWNativeFiles *old = self.nativeFiles[slot];
    if (type == FW_WSD_FILE_END) {
        if (length == sizeof(key)) [old end];
        return;
    }
    if (type != FW_WSD_FILE_BEGIN) return;
    if (old) { [old finish:nil]; return; }
    union {
        struct macdrv_file_panel_request request;
        uint8_t raw[WSD_MAX_PAYLOAD - sizeof(key)];
    } payload;
    length -= sizeof(key);
    FWNativeFiles *item = nil;
    if (key.token && length >= sizeof(payload.request) && !(length & 1) && length <= sizeof(payload.raw) &&
        self.nativeFiles.count < WSD_MAX_WINDOWS) {
        memcpy(payload.raw, bytes + sizeof(key), length);
        if (payload.request.size == length)
            item = [self newFileRequest:&payload.request token:key.token];
    }
    if (!item) { [self sendFiles:FW_FILE_FAILED token:key.token filter:0 paths:nil]; return; }
    if (!self.nativeFiles) self.nativeFiles = [NSMutableDictionary dictionary];
    self.nativeFiles[slot] = item;
    [item start];
}
@end
