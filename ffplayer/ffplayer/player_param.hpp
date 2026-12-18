#ifndef player_param_hpp
#define player_param_hpp

#include <cinttypes>

struct stream_param {
    const char *name;
    const char *paletteStr;
    double latency;
    double partial_start;
    double start_skip;
    double play_duration;
    double playback_rate;
    int loudnorm;
    int arib_convert_text;
    void *stream;
    void *player;
    int(*read_packet)(void *opaque, unsigned char *buf, int buf_size);
    int64_t(*seek)(void *opaque, int64_t offset, int whence);
    void(*cancel)(void *opaque);
    void(*draw_pict)(void *opaque, unsigned char **images, int width, int height, float aspect_ratio, int *linesizes, double t);
    double(*set_duration)(void *opaque, double duration);
    void(*set_soundonly)(void *opaque, int value);
    int(*sound_play)(void *opaque);
    int(*sound_stop)(void *opaque);
    void(*wait_stop)(void *opaque);
    void(*wait_start)(void *opaque);
    void(*send_pause)(void *opaque, int value);
    void(*skip_media)(void *opaque, int value);
    void(*initial_seek)(void *opaque, double value);
    void(*cc_draw)(void *opaque, const char *buffer, int type);
    void(*change_lang)(void *opaque, const char *buffer, int type, int idx);
};

#ifdef __cplusplus
extern "C" {
#endif /* __cplusplus */

void setParam(struct stream_param * param);
void freeParam(struct stream_param * param);
void quitPlayer(struct stream_param * param);

void setARIBtext(struct stream_param * param, int istext);

void restartPlayer(struct stream_param * param);
void seekPlayer(struct stream_param * param, int64_t pos, int64_t bytepos);
void seekPlayerChapter(struct stream_param * param, int inc);
void cycleChancelPlayer(struct stream_param * param, int type);
void setPlaybackRate(struct stream_param * param, double rate);
void pausePlayer(struct stream_param * param, int state);
int getPlayer_pause(struct stream_param * param);

int createParseThread(struct stream_param * param);
int waitParseThread(struct stream_param * param);

#ifdef __cplusplus
}
#endif /* __cplusplus */

#define VIDEO_PICTURE_QUEUE_SIZE 10

#define MAX_AUDIOQ_SIZE (64)
#define MAX_VIDEOQ_SIZE (64)

#define AV_SYNC_THRESHOLD 0.01

#endif /* player_param_hpp */
