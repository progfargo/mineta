/* Small helpers for LVGL fields Zig cannot reach: lv_font_t and friends have
 * bit fields, so they arrive in Zig as opaque types. */
#include "lvgl.h"
#include "src/misc/cache/instance/lv_image_cache.h"
#include "src/misc/lv_text_private.h"
#include "src/misc/lv_area_private.h"

/* Fallback font for glyphs the TTF lacks (LV_SYMBOL_* icons). */
void mineta_font_set_fallback(lv_font_t * font, const lv_font_t * fallback)
{
    font->fallback = fallback;
}

bool mineta_is_label(const lv_obj_t * obj)
{
    return obj != NULL && lv_obj_check_type(obj, &lv_label_class);
}

bool mineta_is_dropdown(const lv_obj_t * obj)
{
    return obj != NULL && lv_obj_check_type(obj, &lv_dropdown_class);
}

/* Whether the object is a text area (to open and close the phone keyboard). */
bool mineta_is_textarea(const lv_obj_t * obj)
{
    return obj != NULL && lv_obj_check_type(obj, &lv_textarea_class);
}

/* Map: PNG decoding, tile images and drawing. lv_image_dsc_t has bit fields,
 * so Zig sees it as opaque and the descriptors are filled in here. */
#include "src/libs/lodepng/lodepng.h"

uint8_t * mineta_png_decode(const uint8_t * data, size_t len, unsigned * w, unsigned * h)
{
    /* LVGL's copy of lodepng returns an lv_draw_buf_t, not raw pixels, and its
     * rows may be padded; a tight RGBA copy is handed back. */
    lv_draw_buf_t * buf = NULL;
    if(lodepng_decode32((unsigned char **)&buf, w, h, data, len) != 0 || buf == NULL) return NULL;
    uint8_t * out = lv_malloc((size_t)(*w) * (*h) * 4);
    if(out != NULL) {
        for(unsigned y = 0; y < *h; y++) {
            lv_memcpy(out + (size_t)y * (*w) * 4, buf->data + (size_t)y * buf->header.stride, (size_t)(*w) * 4);
        }
    }
    lv_draw_buf_destroy(buf);
    return out;
}

void mineta_png_free(uint8_t * p)
{
    lv_free(p);
}

lv_image_dsc_t * mineta_tile_new(const uint8_t * bgra, int w, int h)
{
    lv_image_dsc_t * d = lv_malloc_zeroed(sizeof(lv_image_dsc_t));
    if(d == NULL) return NULL;
    d->header.magic = LV_IMAGE_HEADER_MAGIC;
    d->header.cf = LV_COLOR_FORMAT_XRGB8888;
    d->header.w = w;
    d->header.h = h;
    d->header.stride = w * 4;
    d->data = bgra;
    d->data_size = (uint32_t)(w * h * 4);
    return d;
}

/* A transparent layer (heat, rain). */
lv_image_dsc_t * mineta_tile_new_alpha(const uint8_t * bgra, int w, int h)
{
    lv_image_dsc_t * d = mineta_tile_new(bgra, w, h);
    if(d != NULL) d->header.cf = LV_COLOR_FORMAT_ARGB8888;
    return d;
}

void mineta_tile_free(lv_image_dsc_t * d)
{
    if(d == NULL) return;
    lv_image_cache_drop(d);
    lv_free(d);
}

void mineta_draw_tile(lv_layer_t * layer, const lv_image_dsc_t * d, int x, int y, int w, int h, int smooth)
{
    lv_draw_image_dsc_t dsc;
    lv_draw_image_dsc_init(&dsc);
    dsc.src = d;
    /* The area is the image's own size; the scale applies from the corner. No
       smoothing while a finger moves. */
    lv_area_t a = {x, y, x + d->header.w - 1, y + d->header.h - 1};
    if(w == d->header.w && h == d->header.h) {
        lv_draw_image(layer, &dsc, &a);
        return;
    }
    /* LVGL sizes a scaled image's area from the left edge of its last pixel
       ((w - 1) * scale), so at 3x the last two or three columns and rows are
       never drawn and a light line shows between tiles. So the scale is raised
       until that area reaches w x h, and the image is cut back to w x h. */
    int32_t hw = d->header.w, hh = d->header.h;
    dsc.scale_x = hw > 1 ? (256 * (w - 1)) / (hw - 1) + 1 : (w * 256 + hw - 1) / hw;
    dsc.scale_y = hh > 1 ? (256 * (h - 1)) / (hh - 1) + 1 : (h * 256 + hh - 1) / hh;
    dsc.pivot.x = 0;
    dsc.pivot.y = 0;
    dsc.antialias = smooth;
    lv_area_t keep = {x, y, x + w - 1, y + h - 1};
    lv_area_t old_clip = layer->_clip_area;
    if(lv_area_intersect(&layer->_clip_area, &old_clip, &keep)) lv_draw_image(layer, &dsc, &a);
    layer->_clip_area = old_clip;
}

void mineta_draw_box(lv_layer_t * layer, int x, int y, int w, int h, uint32_t color)
{
    lv_draw_rect_dsc_t dsc;
    lv_draw_rect_dsc_init(&dsc);
    dsc.bg_color = lv_color_hex(color);
    lv_area_t a = {x, y, x + w - 1, y + h - 1};
    lv_draw_rect(layer, &dsc, &a);
}

void mineta_draw_line(lv_layer_t * layer, float x1, float y1, float x2, float y2, int width, uint32_t color, int opa)
{
    lv_draw_line_dsc_t dsc;
    lv_draw_line_dsc_init(&dsc);
    dsc.p1.x = x1;
    dsc.p1.y = y1;
    dsc.p2.x = x2;
    dsc.p2.y = y2;
    dsc.width = width;
    dsc.color = lv_color_hex(color);
    dsc.opa = (lv_opa_t)opa;
    dsc.round_start = 1;
    dsc.round_end = 1;
    lv_draw_line(layer, &dsc);
}

void mineta_draw_dot(lv_layer_t * layer, int cx, int cy, int radius, int border, uint32_t fill, uint32_t border_color)
{
    lv_draw_rect_dsc_t dsc;
    lv_draw_rect_dsc_init(&dsc);
    dsc.bg_color = lv_color_hex(fill);
    dsc.radius = LV_RADIUS_CIRCLE;
    dsc.border_width = border;
    dsc.border_color = lv_color_hex(border_color);
    lv_area_t a = {cx - radius, cy - radius, cx + radius, cy + radius};
    lv_draw_rect(layer, &dsc, &a);
}

int mineta_text_width(const char * text, const lv_font_t * font)
{
    lv_text_attributes_t attr;
    lv_memzero(&attr, sizeof(attr));
    return lv_text_get_width(text, lv_strlen(text), font, &attr);
}

int mineta_font_height(const lv_font_t * font)
{
    return font->line_height;
}

/* A circle, filled or not, with an optional border and a soft shadow. */
void mineta_draw_disc(lv_layer_t * layer, int cx, int cy, int radius, int border, uint32_t fill, int fill_opa, uint32_t border_color, int shadow)
{
    lv_draw_rect_dsc_t dsc;
    lv_draw_rect_dsc_init(&dsc);
    dsc.bg_color = lv_color_hex(fill);
    dsc.bg_opa = (lv_opa_t)fill_opa;
    dsc.radius = LV_RADIUS_CIRCLE;
    dsc.border_width = border;
    dsc.border_color = lv_color_hex(border_color);
    if(shadow > 0) {
        dsc.shadow_width = shadow;
        dsc.shadow_offset_y = shadow / 4;
        dsc.shadow_opa = 100;
        dsc.shadow_color = lv_color_hex(0x000000);
    }
    lv_area_t a = {cx - radius, cy - radius, cx + radius, cy + radius};
    lv_draw_rect(layer, &dsc, &a);
}

/* One glyph (an icon) centred on a point. */
void mineta_draw_glyph(lv_layer_t * layer, const char * text, int cx, int cy, const lv_font_t * font, uint32_t color, int opa)
{
    lv_draw_label_dsc_t dsc;
    lv_draw_label_dsc_init(&dsc);
    dsc.text = text;
    dsc.font = font;
    dsc.color = lv_color_hex(color);
    dsc.opa = (lv_opa_t)opa;
    dsc.align = LV_TEXT_ALIGN_CENTER;
    int w = mineta_text_width(text, font);
    int h = font->line_height;
    lv_area_t t = {cx - w / 2 - 1, cy - h / 2, cx + w / 2 + 1, cy + h / 2};
    lv_draw_label(layer, &dsc, &t);
}

/* Turns an object round, one turn a second, for as long as it lives (or until
 * stopped). lv_anim_t is opaque to Zig, hence here. */
static void spin_exec(void * obj, int32_t angle)
{
    lv_obj_set_style_transform_rotation((lv_obj_t *)obj, angle, 0);
}

void mineta_spin(lv_obj_t * obj, bool on)
{
    bool turning = lv_anim_get(obj, spin_exec) != NULL;
    if(on == turning) return;
    if(!on) {
        lv_anim_delete(obj, spin_exec);
        lv_obj_set_style_transform_rotation(obj, 0, 0);
        return;
    }
    lv_obj_set_style_transform_pivot_x(obj, lv_pct(50), 0);
    lv_obj_set_style_transform_pivot_y(obj, lv_pct(50), 0);
    lv_anim_t a;
    lv_anim_init(&a);
    lv_anim_set_var(&a, obj);
    lv_anim_set_exec_cb(&a, spin_exec);
    lv_anim_set_values(&a, 0, 3600);
    lv_anim_set_duration(&a, 1000);
    lv_anim_set_repeat_count(&a, LV_ANIM_REPEAT_INFINITE);
    lv_anim_start(&a);
}
