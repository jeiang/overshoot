#ifndef OVERSHOOT_H
#define OVERSHOOT_H

#include <stdint.h>

typedef struct overshoot_pipeline overshoot_pipeline;

/* Cameras are the values 0 .. overshoot_camera_count() - 1; src/profiles.zig defines them. */
typedef struct {
    const char *name;
    const char *badge;
    const char *cli_name;
    uint32_t native_width;
    uint32_t native_height;
    float zoom_ratio;
    float file_megabytes_average;
    uint32_t has_flash;
    uint32_t has_date_stamp;
} overshoot_camera_info;

typedef struct {
    uint32_t camera;
    float zoom;
    uint32_t metadata_valid;
    float exposure_time_s;
    float iso;
    float aperture;
    uint32_t flash_fired;
    float focal_length_35mm_capture;
    float temperature_k;
    uint32_t seed;
} overshoot_frame;

typedef struct {
    const uint8_t *pixels;
    uint32_t width;
    uint32_t height;
    uint32_t row_bytes;
} overshoot_source_bgra8;

typedef struct {
    float exposure_time_s;
    /* 1 when the emulated camera's auto flash would fire for this frame. */
    uint32_t flash_needed;
    uint32_t output_width;
    uint32_t output_height;
    uint8_t *output_rgba;
} overshoot_result;

typedef struct {
    /* EXIF orientation, 1 to 8. */
    uint32_t orientation;
    /* "yyyy:MM:dd HH:mm:ss" */
    const char *timestamp;
    /* 0 is auto, 1 on, 2 off. */
    uint32_t flash_mode;
} overshoot_photo;

uint32_t overshoot_camera_count(void);
overshoot_camera_info overshoot_camera_info_get(uint32_t camera);
/* The magnification over the wide end that the camera reaches for a zoom from 0 to 1. */
float overshoot_camera_zoom_ratio(uint32_t camera, float zoom);
overshoot_pipeline *overshoot_preview_create(uint32_t output_width, uint32_t output_height, uint32_t thread_count);
overshoot_pipeline *overshoot_still_create(uint32_t thread_count);
void overshoot_pipeline_destroy(overshoot_pipeline *pipeline);
void overshoot_preview_process(overshoot_pipeline *pipeline, const overshoot_source_bgra8 *source,
                               const overshoot_frame *frame, overshoot_result *result);
void *overshoot_still_staging(overshoot_pipeline *pipeline, uint32_t width, uint32_t height);
void overshoot_still_process(overshoot_pipeline *pipeline, uint32_t width, uint32_t height,
                             const overshoot_frame *frame, overshoot_result *result);
/* Encodes the last photo, with anything drawn on it, as the camera's JPEG file. Returns the size in
   bytes, or 0 on failure; the bytes are valid until the next overshoot_still_process. */
uint32_t overshoot_still_encode(overshoot_pipeline *pipeline, const overshoot_photo *photo,
                                const uint8_t **bytes);

#endif
