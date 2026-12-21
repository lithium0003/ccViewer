//
//  converter_main.c
//  ffconverter
//
//  Created by rei8 on 2019/09/06.
//  Copyright © 2019 lithium03. All rights reserved.
//

#include "converter_main.h"

#include <pthread.h>
#include <string.h>

#include "libavformat/avformat.h"
#include "libavutil/mem.h"

#include "converter_param.h"

extern AVPacket flush_pkt;
extern AVPacket eof_pkt;
extern AVPacket abort_pkt;

const char *FLUSH_STR = "FLUSH";
const char *EOF_STR = "EOF";
const char *ABORT_STR = "ABORT";

static pthread_once_t special_pkt_once = PTHREAD_ONCE_INIT;

static void init_special_packet(AVPacket *pkt, const char *str)
{
    size_t len = strlen(str) + 1;
    uint8_t *buf = (uint8_t *)av_mallocz(len + AV_INPUT_BUFFER_PADDING_SIZE);
    if (buf) {
        memcpy(buf, str, len);
        av_packet_from_data(pkt, buf, (int)len);
    }
}

static void init_all_special_packets(void)
{
    init_special_packet(&flush_pkt, FLUSH_STR);
    init_special_packet(&eof_pkt, EOF_STR);
    init_special_packet(&abort_pkt, ABORT_STR);
}

int averror_eof = AVERROR_EOF;
int averror_exit = AVERROR_EXIT;

void *makeconvert_arg(char *name,
                      char *paletteStr,
                      void *object,
                      double start,
                      double duration,
                      int arib_convert_text,
                      double(*set_duration)(void *opaque, double duration),
                      int(*is_need_wait)(void *opaque, int streamidx),
                      int(*read_packet)(void *opaque, unsigned char *buf, int buf_size),
                      long long(*seek)(void *opaque, long long offset, int whence),
                      void(*cancel)(void *opaque),
                      void(*encode)(void *opaque, double pts, int key, unsigned char **data, int *linesize, int height),
                      void(*encode_sound)(void *opaque, double pts, unsigned char *data, int size, int ch),
                      void(*encode_text)(void *opaque, double pts_s, double pts_e, const char *data, int ass, int ch),
                      void(*finish)(void *opaque),
                      void(*stream_count)(void *opaque, int audios, int main_audio, const char * const audio_language[], int subtitles, int main_subtitle, const char * const subtitle_language[]),
                      void(*stream_select)(void *opaque, int *result, int video_count, const int video_index[], const char * const video_language[], int subtile_count, const int subtile_index[], const char * const subtitle_language[]),
                      void(*finish_stream)(void *opaque, int streamidx))
{
    struct convert_param *param = (struct convert_param *)av_malloc(sizeof(struct convert_param));
    param->name = name;
    param->paletteStr = paletteStr;
    param->stream = object;
    param->start = start;
    param->duration = duration;
    param->arib_convert_text = arib_convert_text;
    param->set_duration = set_duration;
    param->is_need_wait = is_need_wait;
    param->read_packet = read_packet;
    param->seek = seek;
    param->cancel = cancel;
    param->encode = encode;
    param->encode_sound = encode_sound;
    param->encode_text = encode_text;
    param->finish = finish;
    param->stream_count = stream_count;
    param->stream_select = stream_select;
    param->finish_stream = finish_stream;
    return param;
}

int run_play(void *arg)
{
    struct convert_param *param = (struct convert_param *)arg;
    
    setParam(param);

    pthread_once(&special_pkt_once, init_all_special_packets);
    
    createParseThread(param);
    
    return 0;
}

int run_finish(void *arg)
{
    struct convert_param *param = (struct convert_param *)arg;
    
    int status = waitParseThread(param);
    
    freeParam(param);
    av_freep(&arg);
    
    return status;
}

int abort_run(void *arg)
{
    struct convert_param *param = (struct convert_param *)arg;
    cancelConvert(param);

    return 0;
}
