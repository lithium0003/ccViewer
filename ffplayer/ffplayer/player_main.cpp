#include "player_main.hpp"
#include "player_param.hpp"

#include <cstring>
#include <mutex>

#ifdef __cplusplus
extern "C" {
#endif /* __cplusplus */

#include <libavutil/avutil.h>
#include <libavutil/display.h>
#include <libavutil/imgutils.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libswscale/swscale.h>

#ifdef __cplusplus
}
#endif /* __cplusplus */

int averror_eof = AVERROR_EOF;
int averror_exit = AVERROR_EXIT;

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
               void(*draw_pict)(void *opaque, unsigned char **images, int width, int height, float aspect_ratio, int *linesizes, double t),
               double(*set_duration)(void *opaque, double duration),
               void(*set_soundonly)(void *opaque, int value),
               int(*sound_play)(void *opaque),
               int(*sound_stop)(void *opaque),
               void(*wait_stop)(void *opaque),
               void(*wait_start)(void *opaque),
               void(*send_pause)(void *opaque, int value),
               void(*skip_media)(void *opaque, int value),
               void(*initial_seek)(void *opaque, double value),
               void(*cc_draw)(void *opaque, const char *buffer, int type),
               void(*change_lang)(void *opaque, const char *buffer, int type, int idx))
{
    struct stream_param *param = (struct stream_param *)av_malloc(sizeof(struct stream_param));
    param->name = name;
    param->paletteStr = paletteStr;
    param->latency = latency;
    param->partial_start = partial_start;
    param->start_skip = start_skip;
    param->play_duration = play_duration;
    param->playback_rate = playback_rate;
    param->loudnorm = loudnorm;
    param->arib_convert_text = arib_convert_text;
    param->stream = object;
    param->read_packet = read_packet;
    param->seek = seek;
    param->cancel = cancel;
    param->draw_pict = draw_pict;
    param->set_duration = set_duration;
    param->set_soundonly = set_soundonly;
    param->sound_play = sound_play;
    param->sound_stop = sound_stop;
    param->wait_stop = wait_stop;
    param->wait_start = wait_start;
    param->send_pause = send_pause;
    param->skip_media = skip_media;
    param->initial_seek = initial_seek;
    param->cc_draw = cc_draw;
    param->change_lang = change_lang;
    return param;
}

extern AVPacket flush_pkt;
extern AVPacket eof_pkt;
extern AVPacket abort_pkt;

const char *FLUSH_STR = "FLUSH";
const char *EOF_STR = "EOF";
const char *ABORT_STR = "ABORT";

namespace {
std::once_flag special_pkt_once;

void init_special_packet(AVPacket *pkt, const char *str)
{
    size_t len = strlen(str) + 1;
    uint8_t *buf = (uint8_t *)av_mallocz(len + AV_INPUT_BUFFER_PADDING_SIZE);
    if (buf) {
        memcpy(buf, str, len);
        av_packet_from_data(pkt, buf, (int)len);
    }
}
}

int run_play(void *arg)
{
    struct stream_param *param = (struct stream_param *)arg;

    setParam(param);

    std::call_once(special_pkt_once, []() {
        init_special_packet(&flush_pkt, FLUSH_STR);
        init_special_packet(&eof_pkt, EOF_STR);
        init_special_packet(&abort_pkt, ABORT_STR);
    });

    createParseThread(param);

    return 0;
}

int run_finish(void *arg)
{
    struct stream_param *param = (struct stream_param *)arg;

    int status = waitParseThread(param);

    freeParam(param);
    av_freep(&arg);

    return status;
}

int run_quit(void *arg)
{
    struct stream_param *param = (struct stream_param *)arg;
    quitPlayer(param);
    return 0;
}

int run_seek(void *arg, long long pos, long long bytepos)
{
    struct stream_param *param = (struct stream_param *)arg;
    seekPlayer(param, pos, bytepos);
    return 0;
}

int run_seek_chapter(void *arg, int inc)
{
    struct stream_param *param = (struct stream_param *)arg;
    seekPlayerChapter(param, inc);
    return 0;
}

int run_cycle_ch(void *arg, int type)
{
    struct stream_param *param = (struct stream_param *)arg;
    cycleChancelPlayer(param, type);
    return 0;
}

int run_set_playback_rate(void *arg, double rate)
{
    struct stream_param *param = (struct stream_param *)arg;
    setPlaybackRate(param, rate);
    return 0;
}

int run_pause(void *arg, int state)
{
    struct stream_param *param = (struct stream_param *)arg;
    pausePlayer(param, state);
    return 0;
}

int set_latency(void *arg, double latency)
{
    struct stream_param *param = (struct stream_param *)arg;
    param->latency = latency;
    return 0;
}

void *get_object(void *arg)
{
    struct stream_param *param = (struct stream_param *)arg;
    return param->stream;
}

void set_object(void *arg, void *ptr)
{
    struct stream_param *param = (struct stream_param *)arg;
    param->stream = ptr;
}

// send one packet and take the picture out of the decoder at once (no wait for the reorder delay)
static int decode_single(AVCodecContext *ctx, const AVPacket *pkt, AVFrame *frame)
{
    if (avcodec_send_packet(ctx, pkt) < 0) {
        return -1;
    }
    int ret = avcodec_receive_frame(ctx, frame);
    if (ret == AVERROR(EAGAIN)) {
        avcodec_send_packet(ctx, NULL);
        ret = avcodec_receive_frame(ctx, frame);
    }
    return ret;
}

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
                   int *rotation)
{
    if (!out || !width || !height || !linesize || !rotation || max_size <= 0) {
        return -1;
    }
    *out = NULL;
    *rotation = 0;

    const int io_size = 32*1024;
    int result = -1;
    int video_index = -1;
    bool got_frame = false;
    AVStream *st = NULL;
    const AVCodec *codec = NULL;
    AVCodecContext *ctx = NULL;
    AVFrame *frame = NULL;
    AVPacket *pkt = NULL;

    AVFormatContext *fmt = avformat_alloc_context();
    if (!fmt) {
        return -1;
    }
    unsigned char *io_buf = (unsigned char *)av_malloc(io_size);
    AVIOContext *io = io_buf ? avio_alloc_context(io_buf, io_size, 0, opaque, read_packet, NULL, seek) : NULL;
    if (!io) {
        av_free(io_buf);
        avformat_free_context(fmt);
        return -1;
    }
    fmt->pb = io;
    // a thumbnail does not need the exact stream parameters: read less of the file
    if (probe_size > 0) {
        fmt->probesize = probe_size;
    }
    fmt->max_analyze_duration = (robust ? 10 : 2) * AV_TIME_BASE;

    if (avformat_open_input(&fmt, NULL, NULL, NULL) != 0) {
        goto finish;
    }
    if (avformat_find_stream_info(fmt, NULL) < 0) {
        goto finish;
    }
    video_index = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (video_index < 0) {
        goto finish;
    }
    st = fmt->streams[video_index];
    for (unsigned int i = 0; i < fmt->nb_streams; i++) {
        fmt->streams[i]->discard = (int)i == video_index ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    }

    codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) {
        goto finish;
    }
    ctx = avcodec_alloc_context3(codec);
    if (!ctx || avcodec_parameters_to_context(ctx, st->codecpar) < 0) {
        goto finish;
    }
    ctx->time_base = st->time_base;
    // one thread: the picture comes out without the delay of frame threading
    ctx->thread_count = 1;
    if (!robust) {
        ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    }
    if (avcodec_open2(ctx, codec, NULL) < 0) {
        goto finish;
    }

    frame = av_frame_alloc();
    pkt = av_packet_alloc();
    if (!frame || !pkt) {
        goto finish;
    }

    if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) {
        // cover picture of a music file
        got_frame = st->attached_pic.size > 0 && decode_single(ctx, &st->attached_pic, frame) >= 0;
    }
    else {
        if (fmt->duration > 0 && position > 0 && position < 1 && (io->seekable & AVIO_SEEKABLE_NORMAL)) {
            int64_t ts = (int64_t)(fmt->duration * position);
            if (fmt->start_time != AV_NOPTS_VALUE) {
                ts += fmt->start_time;
            }
            // the head stays the target when this fails
            av_seek_frame(fmt, -1, ts, AVSEEK_FLAG_BACKWARD);
        }
        int video_packets = 0;
        if (robust) {
            // as a player does: every packet in order, the first picture that comes out
            // (the decoder drops what it cannot show before the first key frame by itself)
            while (!got_frame && video_packets < 1500 && av_read_frame(fmt, pkt) >= 0) {
                if (pkt->stream_index == video_index) {
                    video_packets++;
                    if (avcodec_send_packet(ctx, pkt) >= 0 && avcodec_receive_frame(ctx, frame) >= 0) {
                        got_frame = true;
                    }
                }
                av_packet_unref(pkt);
            }
            if (!got_frame) {
                // end of the input or the limit: take what the decoder still holds
                avcodec_send_packet(ctx, NULL);
                got_frame = avcodec_receive_frame(ctx, frame) >= 0;
            }
        }
        else {
            // only key frames are decoded: each one is a whole picture by itself
            int key_tries = 0;
            while (!got_frame && video_packets < 600 && key_tries < 5 && av_read_frame(fmt, pkt) >= 0) {
                if (pkt->stream_index == video_index) {
                    video_packets++;
                    if (pkt->flags & AV_PKT_FLAG_KEY) {
                        key_tries++;
                        if (decode_single(ctx, pkt, frame) >= 0) {
                            got_frame = true;
                        }
                        else {
                            avcodec_flush_buffers(ctx);
                        }
                    }
                }
                av_packet_unref(pkt);
            }
        }
    }

    if (got_frame && frame->width > 0 && frame->height > 0 && frame->format >= 0) {
        // shown size: the pixels may not be square
        double sar = 1.0;
        AVRational r = av_guess_sample_aspect_ratio(fmt, st, frame);
        if (r.num > 0 && r.den > 0) {
            sar = av_q2d(r);
        }
        double dw = frame->width * sar;
        double dh = frame->height;
        double scale = (double)max_size / (dw > dh ? dw : dh);
        if (scale > 1) {
            scale = 1;
        }
        int ow = (int)(dw * scale + 0.5);
        int oh = (int)(dh * scale + 0.5);
        if (ow < 1) ow = 1;
        if (oh < 1) oh = 1;

        struct SwsContext *sws = sws_getContext(frame->width, frame->height, (enum AVPixelFormat)frame->format,
                                                ow, oh, AV_PIX_FMT_RGBA, SWS_BILINEAR, NULL, NULL, NULL);
        unsigned char *dst = (unsigned char *)av_malloc((size_t)ow * 4 * oh);
        if (sws && dst) {
            uint8_t *dst_data[4] = { dst, NULL, NULL, NULL };
            int dst_linesize[4] = { ow * 4, 0, 0, 0 };
            if (sws_scale(sws, frame->data, frame->linesize, 0, frame->height, dst_data, dst_linesize) > 0) {
                *out = dst;
                *width = ow;
                *height = oh;
                *linesize = ow * 4;
                dst = NULL;
                result = 0;

                const AVPacketSideData *sd = av_packet_side_data_get(st->codecpar->coded_side_data,
                                                                     st->codecpar->nb_coded_side_data,
                                                                     AV_PKT_DATA_DISPLAYMATRIX);
                if (sd && sd->size >= 9 * sizeof(int32_t)) {
                    double theta = -av_display_rotation_get((const int32_t *)sd->data);
                    if (theta == theta) {
                        int deg = ((int)(theta / 90.0 + (theta >= 0 ? 0.5 : -0.5))) * 90;
                        *rotation = ((deg % 360) + 360) % 360;
                    }
                }
            }
        }
        av_free(dst);
        sws_freeContext(sws);
    }

finish:
    av_packet_free(&pkt);
    av_frame_free(&frame);
    avcodec_free_context(&ctx);
    avformat_close_input(&fmt);
    av_freep(&io->buffer);
    avio_context_free(&io);
    return result;
}

void free_thumbnail(unsigned char *buf)
{
    av_free(buf);
}
