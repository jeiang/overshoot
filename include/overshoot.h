#ifndef OVERSHOOT_H
#define OVERSHOOT_H

#include <stdint.h>

typedef struct overshoot_pipeline overshoot_pipeline;

/* Cameras are the values 0 .. overshoot_camera_count() - 1; src/profiles.zig defines them. */
typedef struct {
    const char *make;
    const char *model;
    const char *name;
    const char *badge;
    const char *cli_name;
    /* 0 is a compact, 1 a phone, 2 a camera with a large sensor. */
    uint32_t kind;
    uint32_t year;
    uint32_t native_width;
    uint32_t native_height;
    float zoom_ratio;
    float file_megabytes_average;
    uint32_t has_flash;
    /* The date stamp's style: 0 is none, 1 Canon's, 2 Nikon's. */
    uint32_t stamp;
    /* 0 for a camera without movies. */
    uint32_t movie_frames_per_second;
    uint32_t movie_sound_rate_hz;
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
    /* 1 for a preview frame of a movie, which has the size that the camera records. */
    uint32_t movie;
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
} overshoot_exposure;

/* Field for field the structs in src/look.zig, which explains them. */
typedef struct {
    uint32_t source_width;
    uint32_t source_height;
    uint32_t output_width;
    uint32_t output_height;
    uint32_t supersample;
    float crop;
    float distortion_k1;
    float chromatic_aberration;
} overshoot_geometry;

typedef struct {
    overshoot_geometry geometry;
    float blur_sigma_px_center;
    float blur_sigma_px_corner_added;
    float gain;
    float flare_add[3];
    float bloom_threshold;
    float bloom_strength;
    float bloom_sigma_px;
    float fringe_strength;
    float vignette_r2[3];
    float vignette_r4[3];
    float smear[3];
    float white_balance[3];
    float hue_map[6][3];
    float saturation;
    float tone_black_clip;
    float tone_contrast;
    float tone_mid;
    float tone_black_lift;
    float nr_luma_threshold;
    float nr_chroma_sigma_px;
    float sharpen_amount;
    float sharpen_sigma_px;
    float noise_luma;
    float noise_luma_cell_px;
    float noise_chroma;
    float noise_chroma_cell_px;
    uint32_t seed;
    float block_steps[2][64];
    uint32_t block_colour_width;
    uint32_t block_colour_height;
} overshoot_look;

typedef struct {
    overshoot_exposure exposure;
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
/* Meters a frame and gives the look that the GPU viewfinder renders in a box of this size. */
overshoot_exposure overshoot_preview_look(const overshoot_source_bgra8 *source, const overshoot_frame *frame,
                                          uint32_t width_max, uint32_t height_max, overshoot_look *look);
/* The same picture from the CPU, which `zig build compare` holds the GPU's to. */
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
