/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Geometry-only fixtures exercise an unextended EV_DISPLAY. No Quartz
 * access; the negotiated path is covered by fex-mode-catalogue.m. */
static BOOL fw_catalogue_dirty __attribute__((unused));
static BOOL __attribute__((unused)) fw_refresh_catalogue(WsdClient *joining, const struct wsd_hello_reply *r)
{
    if (joining.modeCatalogue) abort();
    return NO;
}
static NSData *__attribute__((unused)) fw_modes_for(WsdClient *client)
{
    if (client.modeCatalogue) abort();
    return nil;
}
static void __attribute__((unused)) store_display_modes(const void *p, unsigned len, unsigned offset)
{
    if (len != offset || offset != sizeof(struct wsd_hello_reply)) abort();
}
