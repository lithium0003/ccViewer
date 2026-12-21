#ifndef player_main_hpp
#define player_main_hpp

#include <inttypes.h>

#ifdef __cplusplus
extern "C" {
#endif /* __cplusplus */

extern int averror_eof;
extern int averror_exit;

void *make_arg(const char *name,
               const char *paletteStr,
               double latency,
               double partial_start,
               double start_skip,
               double play_duration,
               double playback_rate,
               int loudnorm,
               int arib_convert_text,
               void *object,
               int(*read_packet)(void *opaque, unsigned char *buf, int buf_size),
               int64_t(*seek)(void *opaque, int64_t offset, int whence),
               void(*cancel)(void *opaque),
               void(*draw_pict)(void *opaque, unsigned char **images, int width, int height, float aspect_ratio, int *linesize, double t),
               double(*set_duration)(void *opaque, double duration),
               void(*set_soundonly)(void *opaque, int value),
               int(*sound_play)(void *opaque),
               int(*sound_stop)(void *opaque),
               void(*wait_stop)(void *opaque),
               void(*wait_start)(void *opaque),
               void(*send_pause)(void *opaque, int value),
               void(*skip_media)(void *opaque, int value),
               void(*initial_skip)(void *opaque, double value),
               void(*cc_draw)(void *opaque, const char *buffer, int type),
               void(*change_lang)(void *opaque, const char *buffer, int type, int idx));

int run_play(void *arg);
int run_finish(void *arg);
int run_quit(void *arg);

int run_seek(void *arg, long long pos, long long bytepos);
int run_seek_chapter(void *arg, int inc);
int run_cycle_ch(void *arg, int type);
int run_set_playback_rate(void *arg, double rate);
int run_pause(void *arg, int state);
int set_latency(void *arg, double latency);

double load_sound(void *arg, float *buffer, int num_packets);

void *get_object(void *arg);
void set_object(void *arg, void *ptr);

// Decode one key frame of the best video stream (or the attached cover picture) as RGBA.
// position: where to take the frame, as a ratio of the duration (0...1).
// max_size: the longer side of the result in pixels.
// probe_size: bytes ffmpeg may read to find the streams (0: default of ffmpeg).
// robust: 0 decodes a key frame alone (least reading). 1 analyzes longer and decodes the packets in order
//         until a picture comes out: for streams the fast way fails on (field pictures, key frames not marked).
// rotation: clockwise angle in degrees (0, 90, 180, 270) the picture must be rotated by to be shown upright.
// Returns 0 and a buffer to release with free_thumbnail(), or a negative value.
int make_thumbnail(void *opaque,
                   int(*read_packet)(void *opaque, unsigned char *buf, int buf_size),
                   int64_t(*seek)(void *opaque, int64_t offset, int whence),
                   double position,
                   int max_size,
                   int64_t probe_size,
                   int robust,
                   unsigned char **out,
                   int *width,
                   int *height,
                   int *linesize,
                   int *rotation);
void free_thumbnail(unsigned char *buf);

#ifdef __cplusplus
}
#endif /* __cplusplus */

#endif /* player_main_hpp */
