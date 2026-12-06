#include "player_base.hpp"

AVPacket flush_pkt = { };
AVPacket eof_pkt = { };
AVPacket abort_pkt = { };

extern char *FLUSH_STR;
extern char *EOF_STR;
extern char *ABORT_STR;

#ifdef __cplusplus
extern "C" {
#endif /* __cplusplus */

void setParam(struct stream_param * param)
{
    Player *player = new Player();
    param->player = player;
    player->name = param->name;
    player->param = param;

    player->arib_to_text = param->arib_convert_text != 0;
    player->playback_rate = param->playback_rate;
    player->loudnorm = param->loudnorm != 0;
}

void freeParam(struct stream_param * param)
{
    printf("freeParam\n");
    if(!param) return;
    auto player = (Player *)param->player;
    param->player = nullptr;
    param->stream = nullptr;
    player->param = nullptr;
    delete player;
}

void quitPlayer(struct stream_param * param)
{
    printf("quitPlayer\n");
    if(!param) return;
    auto player = (Player *)param->player;
    if(!player) return;
    player->Quit();
}

double load_sound(void *arg, float *buffer, int num_packets)
{
    if(!arg) return -1;
    struct stream_param *param = (struct stream_param *)arg;
    auto player = (Player *)param->player;
    if(!player) return -1;
    return player->load_sound(buffer, num_packets);
}

void seekPlayer(struct stream_param * param, int64_t pos, int64_t bytepos)
{
    if(!param) return;
    auto player = (Player *)param->player;
    if(!player) return;
    player->seek(pos, bytepos);
}

void seekPlayerChapter(struct stream_param * param, int inc)
{
    if(!param) return;
    auto player = (Player *)param->player;
    if(!player) return;
    player->seek_chapter(inc);
}

void cycleChancelPlayer(struct stream_param * param, int type)
{
    if(!param) return;
    auto player = (Player *)param->player;
    if(!player) return;
    switch (type) {
        case 0:
            player->stream_cycle_channel(AVMEDIA_TYPE_VIDEO);
            break;
        case 1:
            player->stream_cycle_channel(AVMEDIA_TYPE_AUDIO);
            break;
        case 2:
            player->stream_cycle_channel(AVMEDIA_TYPE_SUBTITLE);
            break;

        default:
            break;
    }
}

void setPlaybackRate(struct stream_param * param, double rate)
{
    if(!param) return;
    auto player = (Player *)param->player;
    if(!player) return;
    player->set_playback_rate(rate);
}

void pausePlayer(struct stream_param * param, int state)
{
    if(!param) return;
    auto player = (Player *)param->player;
    if(!player) return;
    player->set_pause(state == 1);
}

int decode_thread(struct stream_param *stream);
int video_thread(Player *is);
int video_present_thread(Player *is);
void audio_thread(Player *is);
int subtitle_thread(Player *is);

int createParseThread(struct stream_param * param) {
    ((Player *)param->player)->parse_thread = std::thread(decode_thread, param);
    return 0;
}

int waitParseThread(struct stream_param * param) {
    ((Player *)param->player)->parse_thread.join();
    ((Player *)param->player)->Finalize();
    return ((Player *)param->player)->ret;
}


#ifdef __cplusplus
}
#endif /* __cplusplus */

Player::Player() : audio(this), subtitle(this), video(this)
{
}

void Player::setPause(bool value)
{
    if(!param) return;
    struct stream_param *p = (struct stream_param *)param;
    pause = value;
    p->send_pause(p->stream, value ? 1: 0);
}

void Player::Quit()
{
    if(!param) return;
    quit = true;
    clear_soundbuffer();
    {
        std::unique_lock<std::mutex> lk(video.pictq_mutex);
        video.pictq_cond.notify_one();
    }
    if (video.videoStream >= 0) {
        av_log(NULL, AV_LOG_INFO, "video abort.\n");
        video.videoq.AbortQueue();
    }
    if (audio.audioStream >= 0) {
        av_log(NULL, AV_LOG_INFO, "audio abort.\n");
        audio.audioq.AbortQueue();
    }
    if (subtitle.subtitleStream >= 0) {
        av_log(NULL, AV_LOG_INFO, "subtitle abort.\n");
        subtitle.subtitleq.AbortQueue();
    }
    av_usleep(15*1000);
}

bool Player::IsQuit(bool pure)
{
    if (pure)
        return audio.audio_fin && video.video_fin;
    return quit || (audio.audio_fin && video.video_fin);
}

void Player::Finalize()
{
    Quit();
    if(!param) return;

    if(parse_thread.joinable()){
        parse_thread.join();
    }
    if(video_thread.joinable()){
        video_thread.join();
    }
    audio.cond_full.notify_all();
    if(audio_thread.joinable()){
        audio_thread.join();
    }
    if(subtitle_thread.joinable()){
        subtitle_thread.join();
    }
    if(display_thread.joinable()){
        display_thread.join();
    }
}

int decode_thread(struct stream_param *stream)
{
    av_log(NULL, AV_LOG_INFO, "decode_thread start\n");

    Player *player = (Player *)stream->player;
    player->ret = -1;
    player->video.video_eof = false;
    player->audio.audio_eof = Player::AudioInfo::playing;
    player->audio.audio_fin = false;
    player->video.video_fin = false;
    player->quit = false;
    player->master_clock_offset = std::nan("");
    player->master_clock_start = AV_NOPTS_VALUE;
    player->audio_clock_base = std::nan("");
    player->audio_last_call = AV_NOPTS_VALUE;
    player->video.video_clock_start = std::nan("");
    player->video.video_clock = std::nan("");
    player->video.frame_last_pts = std::nan("");
    player->video.frame_last_clock = std::nan("");
    player->video.frame_pts_offset = 0;
    player->video.frame_prev_pts = std::nan("");

    int video_index = -1;
    int audio_index = -1;
    int subtitle_index = -1;

    player->video.videoStream = -1;
    player->audio.audioStream = -1;
    player->subtitle.subtitleStream = -1;

    player->pFormatCtx = avformat_alloc_context();
    unsigned char *buffer = (unsigned char *)av_malloc(32*1024);
    AVIOContext *pIoCtx = avio_alloc_context(
            buffer,
            32*1024,
            0,
            stream->stream,
            stream->read_packet,
            NULL,
            stream->seek
    );
    AVPacket packet = { }, *inpkt = &packet;
    // true when the input gave up reading (network lost etc.), not at the normal end of file
    bool io_error = false;
    player->pFormatCtx->pb = pIoCtx;
    const char *filename = stream->name;

    av_log(NULL, AV_LOG_VERBOSE, "avformat_open_input()\n");
    // Open video file
    if (player->IsQuit() || avformat_open_input(&player->pFormatCtx, filename, NULL, NULL) != 0) {
        printf("avformat_open_input() failed %s\n", filename);
        goto failed_open;
    }

    av_log(NULL, AV_LOG_VERBOSE, "avformat_find_stream_info()\n");
    // Retrieve stream information
    if (player->IsQuit() || avformat_find_stream_info(player->pFormatCtx, NULL) < 0) {
        printf("avformat_find_stream_info() failed %s\n", filename);
        goto failed_run;
    }

    if(player->IsQuit()) {
        goto failed_run;
    }

    av_log(NULL, AV_LOG_VERBOSE, "av_dump_format()\n");
    // Dump information about file onto standard error
    av_dump_format(player->pFormatCtx, 0, filename, 0);

    if(player->IsQuit()) {
        goto failed_run;
    }

    for(unsigned int stream_index = 0; stream_index<player->pFormatCtx->nb_streams; stream_index++)
        player->pFormatCtx->streams[stream_index]->discard = AVDISCARD_ALL;

    if(player->IsQuit()) {
        goto failed_run;
    }

    av_log(NULL, AV_LOG_VERBOSE, "av_find_best_stream()\n");
    // Find the first video and audio stream
    video_index = av_find_best_stream(player->pFormatCtx, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    audio_index = av_find_best_stream(player->pFormatCtx, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    subtitle_index = av_find_best_stream(player->pFormatCtx, AVMEDIA_TYPE_SUBTITLE, -1, (audio_index >= 0 ? audio_index : video_index), NULL, 0);
    if (audio_index >= 0) {
        av_log(NULL, AV_LOG_VERBOSE, "audio stream open()\n");
        player->stream_component_open(audio_index);
    }
    if (video_index >= 0) {
        av_log(NULL, AV_LOG_VERBOSE, "video stream open()\n");
        player->stream_component_open(video_index);
    }
    if (subtitle_index >= 0) {
        av_log(NULL, AV_LOG_VERBOSE, "subtitle stream open()\n");
        player->stream_component_open(subtitle_index);
    }

    if(player->IsQuit()) {
        goto failed_run;
    }

    player->sync_type = Player::sync_source::sync_audio;
    if (player->video.videoStream < 0 || player->audio.audioStream < 0) {
        if (player->video.videoStream < 0) {
            av_log(NULL, AV_LOG_VERBOSE, "video missing\n");
            player->video.video_eof = true;
            player->video.video_fin = true;
            stream->set_soundonly(stream->stream, 1);
        }
        else {
            av_log(NULL, AV_LOG_VERBOSE, "audio missing\n");
            player->sync_type = Player::sync_source::sync_timer;
            player->audio.audio_eof = Player::AudioInfo::audio_eof_enum::eof;
            player->audio.audio_fin = true;
            stream->set_soundonly(stream->stream, 2);
        }
    }

    if(!player->video.video_eof)
        player->display_thread = std::thread(video_present_thread, player);

    player->media_duration = stream->set_duration(stream->stream, player->get_duration());
    stream->wait_stop(stream->stream);

    if (__builtin_isfinite(stream->start_skip)) {
        stream->initial_seek(stream->stream, stream->start_skip);
    }
    else if (__builtin_isfinite(stream->partial_start)) {
        stream->initial_seek(stream->stream, stream->partial_start * player->media_duration);
    }

    // main decode loop
    av_log(NULL, AV_LOG_INFO, "decode_thread read loop\n");
    for (;;) {
        if (player->IsQuit()) {
            break;
        }
        // seek stuff goes here
        if(player->seek_req_type == Player::seek_type_next) {
            // if no chapter, skip to next media
            if(!player->pFormatCtx->nb_chapters) {
                player->seek_req_type = Player::seek_type_none;
                player->seek_pos = AV_NOPTS_VALUE;
                stream->wait_stop(stream->stream);
                av_log(NULL, AV_LOG_INFO, "last media, next\n");
                stream->skip_media(stream->stream, 1);
                continue;
            }

            // next chapter
            int64_t pos = (int64_t)(player->get_master_clock() * AV_TIME_BASE);
            /* find the current chapter */
            int i;
            for (i = 0; i < player->pFormatCtx->nb_chapters; i++) {
                AVChapter *ch = player->pFormatCtx->chapters[i];
                if (av_compare_ts(pos, AV_TIME_BASE_Q, ch->start, ch->time_base) < 0) {
                    i--;
                    break;
                }
            }
            i += (int)player->seek_pos;
            i = FFMAX(i, 0);
            if (i >= player->pFormatCtx->nb_chapters) {
                player->seek_req_type = Player::seek_type_none;
                player->seek_pos = AV_NOPTS_VALUE;
                stream->wait_stop(stream->stream);
                av_log(NULL, AV_LOG_INFO, "last media, next\n");
                stream->skip_media(stream->stream, 1);
                continue;
            }
            player->seek_pos = av_rescale_q(player->pFormatCtx->chapters[i]->start, player->pFormatCtx->chapters[i]->time_base, AV_TIME_BASE_Q);
            player->seek_req_type = Player::seek_type_pos;
        }
        if(player->seek_req_type == Player::seek_type_prev) {
            // if no chapter, skip to start
            if(!player->pFormatCtx->nb_chapters) {
                if (player->get_master_clock() < 10) {
                    player->seek_req_type = Player::seek_type_none;
                    player->seek_pos = AV_NOPTS_VALUE;
                    stream->wait_stop(stream->stream);
                    av_log(NULL, AV_LOG_INFO, "media, prev\n");
                    stream->skip_media(stream->stream, -1);
                    continue;
                }
                else {
                    av_log(NULL, AV_LOG_INFO, "go back to start\n");
                    player->seek_pos = (player->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : player->pFormatCtx->start_time;
                    player->seek_req_type = Player::seek_type_pos;
                    continue;
                }
            }

            // previous chapter
            int64_t pos = (int64_t)((player->get_master_clock() - 5) * AV_TIME_BASE);
            /* find the current chapter */
            int i;
            for (i = 0; i < player->pFormatCtx->nb_chapters; i++) {
                AVChapter *ch = player->pFormatCtx->chapters[i];
                if (av_compare_ts(pos, AV_TIME_BASE_Q, ch->start, ch->time_base) < 0) {
                    break;
                }
            }
            i += (int)player->seek_pos;
            if(i < 0) {
                if (player->get_master_clock() < 10) {
                    player->seek_req_type = Player::seek_type_none;
                    player->seek_pos = AV_NOPTS_VALUE;
                    stream->wait_stop(stream->stream);
                    av_log(NULL, AV_LOG_INFO, "media, prev\n");
                    stream->skip_media(stream->stream, -1);
                }
                else {
                    av_log(NULL, AV_LOG_INFO, "go back to start\n");
                    player->seek_pos = (player->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : player->pFormatCtx->start_time;
                    player->seek_req_type = Player::seek_type_pos;
                }
            }
            else {
                player->seek_pos = av_rescale_q(player->pFormatCtx->chapters[i]->start, player->pFormatCtx->chapters[i]->time_base, AV_TIME_BASE_Q);
                player->seek_req_type = Player::seek_type_pos;
            }
            continue;
        }
        if (player->seek_req_type == Player::seek_type_byte) {
            auto target_byte_position = player->seek_pos;
            int ret1 = avformat_seek_file(player->pFormatCtx, -1, INT64_MIN, target_byte_position, INT64_MAX, AVSEEK_FLAG_BYTE);
            if (ret1 < 0) {
                char buf[AV_ERROR_MAX_STRING_SIZE];
                char *errstr = av_make_error_string(buf, AV_ERROR_MAX_STRING_SIZE, ret1);
                av_log(NULL, AV_LOG_ERROR, "error avformat_seek_file() %d %s\n", ret1, errstr);
                //error = true;
            }
            else {
                player->master_clock_offset = std::nan("");
                player->master_clock_start = AV_NOPTS_VALUE;
                if (player->audio.audioStream >= 0) {
                    player->audio.audio_eof = Player::AudioInfo::audio_eof_enum::playing;
                    av_log(NULL, AV_LOG_INFO, "audio flush request\n");
                    player->audio.audioq.flush();
                }
                if (player->video.videoStream >= 0) {
                    player->video.video_eof = false;
                    av_log(NULL, AV_LOG_INFO, "video flush request\n");
                    player->video.videoq.flush();
                }
                if (player->subtitle.subtitleStream >= 0) {
                    av_log(NULL, AV_LOG_INFO, "subtitle flush request\n");
                    player->subtitle.subtitleq.flush();
                }
                player->video.pictq_active_serial = player->subtitle.subpictq_active_serial = av_gettime();
                player->clear_soundbuffer();
                if(!player->video.video_fin) {
                    player->seek_done = av_gettime();
                }
            }
            player->prev_video_pts = std::nan("");
            player->prev_sound_pts = std::nan("");
            player->seek_req_type = Player::seek_type_none;
            player->seek_pos = AV_NOPTS_VALUE;
            if(player->seek_done == AV_NOPTS_VALUE) {
                stream->wait_stop(stream->stream);
            }
            continue;
        }
        if (player->seek_req_type == Player::seek_type_pos) {
            auto seek_pos = player->seek_pos;
            auto seek_time = seek_pos - ((player->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : player->pFormatCtx->start_time);
            if(seek_pos < 0) seek_pos = 0;
            av_log(NULL, AV_LOG_INFO, "stream seek request receive %.2f(%lld)\n", (double)(seek_pos) * av_q2d(AV_TIME_BASE_Q), seek_pos);
            int stream_index = -1;
            int ret1 = av_seek_frame(player->pFormatCtx, stream_index, seek_pos, 0);
            if (ret1 < 0) {
                char buf[AV_ERROR_MAX_STRING_SIZE];
                char *errstr = av_make_error_string(buf, AV_ERROR_MAX_STRING_SIZE, ret1);
                av_log(NULL, AV_LOG_ERROR, "error avformat_seek_file() %d %s\n", ret1, errstr);
                //error = true;
            }
            if (ret1 >=0) {
                player->master_clock_offset = std::nan("");
                player->master_clock_start = AV_NOPTS_VALUE;
                if (player->audio.audioStream >= 0) {
                    player->audio.audio_eof = Player::AudioInfo::audio_eof_enum::playing;
                    av_log(NULL, AV_LOG_INFO, "audio flush request\n");
                    player->audio.audioq.flush();
                }
                if (player->video.videoStream >= 0) {
                    player->video.video_eof = false;
                    av_log(NULL, AV_LOG_INFO, "video flush request\n");
                    player->video.videoq.flush();
                }
                if (player->subtitle.subtitleStream >= 0) {
                    av_log(NULL, AV_LOG_INFO, "subtitle flush request\n");
                    player->subtitle.subtitleq.flush();
                }
                player->video.pictq_active_serial = player->subtitle.subpictq_active_serial = av_gettime();
                player->clear_soundbuffer();
                if(!player->video.video_fin) {
                    player->seek_done = av_gettime();
                }
                player->anchor_sound_offset = (double)(seek_time) * av_q2d(AV_TIME_BASE_Q);
                player->anchor_video_offset = (double)(seek_time) * av_q2d(AV_TIME_BASE_Q);
                player->anchor_sound_pts = std::nan("");
                player->anchor_video_pts = std::nan("");
            }
            player->prev_video_pts = std::nan("");
            player->prev_sound_pts = std::nan("");
            player->seek_req_type = Player::seek_type_none;
            player->seek_pos = AV_NOPTS_VALUE;
            if(player->seek_done == AV_NOPTS_VALUE) {
                stream->wait_stop(stream->stream);
            }
            continue;
        }

        if ((player->audio.audioStream < 0 && player->video.videoq.size() > MAX_VIDEOQ_SIZE) ||
            (player->video.videoStream < 0 && player->audio.audioq.size() > MAX_AUDIOQ_SIZE) ||
            (player->audio.audioq.size() > MAX_AUDIOQ_SIZE || player->video.videoq.size() > MAX_VIDEOQ_SIZE)) {
            av_usleep(10*1000);
            continue;
        }
        int ret1 = av_read_frame(player->pFormatCtx, inpkt);
        if (ret1 < 0) {
            av_packet_unref(inpkt);
            if (ret1 == AVERROR(EAGAIN))
                continue;
            // same as ffplay: decide by the state of the input, not by the error value.
            // read_packet returns AVERROR_EXIT when it gives up, which sets pb->error and eof_reached.
            AVIOContext *pb = player->pFormatCtx->pb;
            if (ret1 == AVERROR_EOF || (pb && (avio_feof(pb) || pb->error))) {
                if (pb && pb->error && !player->IsQuit()) {
                    io_error = true;
                    av_log(NULL, AV_LOG_INFO, "decoder I/O Error\n");
                }
                else {
                    av_log(NULL, AV_LOG_INFO, "decoder EOF\n");
                }
                if (player->video.videoStream >= 0) {
                    av_log(NULL, AV_LOG_INFO, "video EOF request\n");
                    player->video.videoq.putEOF();
                }
                if (player->audio.audioStream >= 0) {
                    av_log(NULL, AV_LOG_INFO, "audio EOF request\n");
                    player->audio.audioq.putEOF();
                }
                if (player->subtitle.subtitleStream >= 0) {
                    av_log(NULL, AV_LOG_INFO, "subtitle EOF request\n");
                    player->subtitle.subtitleq.putEOF();
                }

                while (!(player->IsQuit() || player->seek_req_type != Player::seek_type_none)) {
                    av_usleep(15*1000);
                }

                if (player->seek_req_type != Player::seek_type_none) continue;
                break;
            }
            // other errors (a broken packet etc.) are temporary: keep reading
            char buf[AV_ERROR_MAX_STRING_SIZE];
            char *errstr = av_make_error_string(buf, AV_ERROR_MAX_STRING_SIZE, ret1);
            av_log(NULL, AV_LOG_ERROR, "error av_read_frame() %d %s\n", ret1, errstr);
            av_usleep(10*1000);
            continue;
        }
        if (io_error) {
            // read again after a seek: the input has recovered
            io_error = false;
            player->pFormatCtx->pb->error = 0;
        }
        inpkt->time_base = player->pFormatCtx->streams[inpkt->stream_index]->time_base;
        if (!__builtin_isfinite(player->master_clock_offset)) {
            player->master_clock_start = av_gettime();
            player->master_clock_offset = inpkt->pts * av_q2d(player->pFormatCtx->streams[inpkt->stream_index]->time_base) - ((player->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : player->pFormatCtx->start_time) * av_q2d(AV_TIME_BASE_Q);
        }

        if (inpkt->stream_index == player->video.videoStream) {
            player->video.videoq.put(inpkt);
        }
        else if (inpkt->stream_index == player->audio.audioStream) {
            player->audio.audioq.put(inpkt);
        }
        else if (inpkt->stream_index == player->subtitle.subtitleStream) {
            player->subtitle.subtitleq.put(inpkt);
        }
        av_packet_unref(inpkt);
    }
    av_log(NULL, AV_LOG_INFO, "decode_thread read loop end\n");
    /* all done - wait for it */
    while (!player->IsQuit(true)) {
        av_usleep(15*1000);
    }

    finish:
    av_log(NULL, AV_LOG_INFO, "decode_thread end\n");
    // -2: the input gave up in the middle (the caller resumes from the current position)
    player->ret = io_error ? -2 : 0;
    failed_run:
    avformat_close_input(&player->pFormatCtx);
    failed_open:
    av_freep(&pIoCtx);
    return player->ret;
}

int Player::stream_component_open(int stream_index)
{
    std::shared_ptr<AVCodecContext> codecCtx;
    const AVCodec *codec;
    struct stream_param *p = (struct stream_param *)param;

    if (stream_index < 0 || (unsigned)stream_index >= pFormatCtx->nb_streams) {
        return -1;
    }

    codec = avcodec_find_decoder(pFormatCtx->streams[stream_index]->codecpar->codec_id);
    if (!codec) {
        av_log(NULL, AV_LOG_PANIC, "Unsupported codec!\n");
        return -1;
    }

    codecCtx = std::shared_ptr<AVCodecContext>(avcodec_alloc_context3(codec), [](AVCodecContext *ptr) {avcodec_free_context(&ptr); });
    if (avcodec_parameters_to_context(codecCtx.get(), pFormatCtx->streams[stream_index]->codecpar) < 0) {
        av_log(NULL, AV_LOG_PANIC, "Couldn't copy codec parameter to codec context\n");
        return -1;
    }
    codecCtx->time_base = pFormatCtx->streams[stream_index]->time_base;

    AVDictionary *opts = NULL;
    av_dict_set(&opts, "threads", "auto", 0);
    if(codecCtx->codec_id == AV_CODEC_ID_ARIB_CAPTION) {
        if(arib_to_text) {
            av_dict_set_int(&opts, "sub_type", SUBTITLE_TEXT, 0);
        }
        else {
            av_dict_set_int(&opts, "sub_type", SUBTITLE_BITMAP, 0);
        }
    }
    if (codecCtx->codec_id == AV_CODEC_ID_DVD_SUBTITLE && codecCtx->extradata_size == 0) {
        av_log(NULL, AV_LOG_INFO, "DVD Subtitle extradata is empty. Injecting fallback palette.\n");

        if(p->paletteStr && strlen(p->paletteStr) > 0) {
            int pal_len = (int)strlen(p->paletteStr);
            codecCtx->extradata = (uint8_t *)av_mallocz(pal_len + AV_INPUT_BUFFER_PADDING_SIZE);
            if (codecCtx->extradata) {
                memcpy(codecCtx->extradata, p->paletteStr, pal_len);
                codecCtx->extradata_size = pal_len;
            }
        }
        else {
            const char *fallback_pal =
                    "palette: "
                    "000000, ffffff, 000000, 7f7f7f, "
                    "000000, ffffff, 000000, 7f7f7f, "
                    "000000, ffffff, 000000, 7f7f7f, "
                    "000000, ffffff, 000000, 7f7f7f";

            int pal_len = (int)strlen(fallback_pal);
            codecCtx->extradata = (uint8_t *)av_mallocz(pal_len + AV_INPUT_BUFFER_PADDING_SIZE);
            if (codecCtx->extradata) {
                memcpy(codecCtx->extradata, fallback_pal, pal_len);
                codecCtx->extradata_size = pal_len;
            }
        }
    }
    int ret = avcodec_open2(codecCtx.get(), codec, &opts);
    av_dict_free(&opts);
    if (ret < 0) {
        av_log(NULL, AV_LOG_PANIC, "Unsupported codec!\n");
        return -1;
    }

    AVDictionaryEntry *lang = av_dict_get(pFormatCtx->streams[stream_index]->metadata, "language", NULL,0);
    pFormatCtx->streams[stream_index]->discard = AVDISCARD_DEFAULT;

    switch (codecCtx->codec_type) {
        case AVMEDIA_TYPE_AUDIO:
            audio.audioStream = stream_index;
            audio.audio_st = pFormatCtx->streams[stream_index];
            av_channel_layout_copy(&audio.audio_filter_src.ch_layout, &codecCtx->ch_layout);
            audio.audio_ctx = std::move(codecCtx);
            audio.audio_eof = AudioInfo::audio_eof_enum::playing;
            audio.audio_filter_src = AudioInfo::AudioParams();
            if(lang) {
                audio.language = lang->value;
            }
            else {
                audio.language = "";
            }
            audio_thread = std::thread(::audio_thread, this);
            if(!pause) {
                setPause(p->sound_play(p->stream) != 1);
            }
            break;
        case AVMEDIA_TYPE_VIDEO:
            video.videoStream = stream_index;
            video.video_st = pFormatCtx->streams[stream_index];
            if(lang) {
                video.language = lang->value;
            }
            else {
                video.language = "";
            }

            video.video_clock_start = std::nan("");
            video.video_clock = std::nan("");
            video.frame_last_pts = std::nan("");
            video.frame_last_clock = std::nan("");
            video.frame_pts_offset = 0;
            video.frame_prev_pts = std::nan("");
            {
                video.video_SAR = codecCtx->sample_aspect_ratio;
                double aspect_ratio = av_q2d(codecCtx->sample_aspect_ratio);
                if (aspect_ratio <= 0.0) {
                    aspect_ratio = 1;
                }
                video.video_srcheight = codecCtx->height;
                video.video_srcwidth = codecCtx->width;
            }
            video.video_eof = false;
            video.video_ctx = std::move(codecCtx);
            video_thread = std::thread(::video_thread, this);
            break;
        case AVMEDIA_TYPE_SUBTITLE:
            subtitle.subtitleStream = stream_index;
            subtitle.subtitle_ctx = std::move(codecCtx);
            if(lang) {
                subtitle.language = lang->value;
            }
            else {
                subtitle.language = "";
            }
            subtitle_thread = std::thread(::subtitle_thread, this);
            break;
        default:
            pFormatCtx->streams[stream_index]->discard = AVDISCARD_ALL;
            break;
    }
    return 0;
}

void Player::stream_component_close(int stream_index)
{
    AVFormatContext *ic = pFormatCtx;

    if (stream_index < 0 || (unsigned int)stream_index >= ic->nb_streams)
        return;

    AVCodecParameters *codecpar = ic->streams[stream_index]->codecpar;

    switch (codecpar->codec_type) {
        case AVMEDIA_TYPE_AUDIO:
            audio.audioq.AbortQueue();
            clear_soundbuffer();
            if(audio_thread.joinable())
                audio_thread.join();
            audio.audioq.clear();
            clear_soundbuffer();
            break;
        case AVMEDIA_TYPE_VIDEO:
            video.videoq.AbortQueue();
            destory_pictures();
            if (video_thread.joinable())
                video_thread.join();
            video.videoq.clear();
            destory_pictures();
            if (video.img_convert_ctx) {
                sws_freeContext(video.img_convert_ctx);
                video.img_convert_ctx = NULL;
            }
            break;
        case AVMEDIA_TYPE_SUBTITLE:
            subtitle.subtitleq.AbortQueue();
            if (subtitle_thread.joinable())
                subtitle_thread.join();
            subtitle.subtitleq.clear();
            subtitle.subpictq.clear();
            break;
        default:
            break;
    }

    ic->streams[stream_index]->discard = AVDISCARD_ALL;
    switch (codecpar->codec_type) {
        case AVMEDIA_TYPE_AUDIO:
            audio.audio_st = NULL;
            audio.audioStream = -1;
            break;
        case AVMEDIA_TYPE_VIDEO:
            video.video_st = NULL;
            video.videoStream = -1;
            break;
        case AVMEDIA_TYPE_SUBTITLE:
            subtitle.subtitleStream = -1;
            break;
        default:
            break;
    }
}


struct AVDictionary {
    int count;
    AVDictionaryEntry *elems;
};

bool Player::Configure_VideoFilter(AVFilterContext **filt_in, AVFilterContext **filt_out, AVFrame *frame, AVFilterGraph *graph)
{
    AVFilterContext *filt_deint = NULL;
    char args[256];

    AVBufferSrcParameters *par = av_buffersrc_parameters_alloc();
    if (!par)
        return false;

    *filt_in = avfilter_graph_alloc_filter(graph, avfilter_get_by_name("buffer"), "buffer");
    if(!*filt_in) {
        av_freep(&par);
        return false;
    }

    AVRational fr = av_guess_frame_rate(pFormatCtx, video.video_st, NULL);
    par->format              = frame->format;
    par->time_base           = video.video_st->time_base;
    par->width               = frame->width;
    par->height              = frame->height;
    par->sample_aspect_ratio = video.video_st->codecpar->sample_aspect_ratio;
    par->color_space         = frame->colorspace;
    par->color_range         = frame->color_range;
    par->alpha_mode          = frame->alpha_mode;
    par->frame_rate          = fr;
    par->hw_frames_ctx       = frame->hw_frames_ctx;

    if(av_buffersrc_parameters_set(*filt_in, par) < 0) {
        av_freep(&par);
        return false;
    }

    if(avfilter_init_dict(*filt_in, NULL) < 0) {
        av_freep(&par);
        return false;
    }
    av_freep(&par);
    
    *filt_out = avfilter_graph_alloc_filter(graph, avfilter_get_by_name("buffersink"), "buffersink");
    if (!*filt_out) {
        av_log(NULL, AV_LOG_ERROR, "Cannot create buffer sink\n");
        return false;
    }

    enum AVPixelFormat pix_fmts[] = { AV_PIX_FMT_YUV420P };
    av_opt_set_array(
            *filt_out,
            "pixel_formats",
            AV_OPT_SEARCH_CHILDREN,
            0,
            1,
            AV_OPT_TYPE_PIXEL_FMT,
            pix_fmts
    );
    if (avfilter_init_dict(*filt_out, NULL) < 0) {
        av_log(NULL, AV_LOG_ERROR, "Cannot initialize buffer sink\n");
        return false;
    }

    auto filt_input = *filt_in;
    if(video.video_ctx->pix_fmt != video.video_ctx->sw_pix_fmt){
        AVFilterContext *filt_download = NULL;
        snprintf(args, sizeof(args), "");
        if (avfilter_graph_create_filter(
                &filt_download,
                avfilter_get_by_name("hwdownload"),
                "hwdownload",
                args,
                NULL,
                graph
        ) < 0)
        {
            return false;
        }
        if (avfilter_link(filt_input, 0, filt_download, 0) != 0)
        {
            return false;
        }
        filt_input = filt_download;

        AVFilterContext *filt_format = NULL;
        snprintf(args, sizeof(args), "pix_fmts=nv12");
        if (avfilter_graph_create_filter(
                &filt_format,
                avfilter_get_by_name("format"),
                "format",
                args,
                NULL,
                graph
        ) < 0)
        {
            return false;
        }
        if (avfilter_link(filt_input, 0, filt_format, 0) != 0)
        {
            return false;
        }
        filt_input = filt_format;
    }
    if (video.deinterlace && playback_rate <= 1.2) {
        snprintf(args, sizeof(args), "mode=send_frame:parity=auto:deint=all");
        if (avfilter_graph_create_filter(
                &filt_deint,
                avfilter_get_by_name("bwdif"),
                "deinterlace",
                args,
                NULL,
                graph
        ) < 0)
        {
            return false;
        }
        if (avfilter_link(filt_input, 0, filt_deint, 0) != 0)
        {
            return false;
        }
        filt_input = filt_deint;
    }

    // apply the display matrix (rotation / flip) like ffplay's autorotate
    {
        const int32_t *displaymatrix = NULL;
        const AVFrameSideData *sd = av_frame_get_side_data(frame, AV_FRAME_DATA_DISPLAYMATRIX);
        if (sd) {
            displaymatrix = (const int32_t *)sd->data;
        }
        if (!displaymatrix) {
            const AVPacketSideData *psd = av_packet_side_data_get(video.video_st->codecpar->coded_side_data,
                                                                  video.video_st->codecpar->nb_coded_side_data,
                                                                  AV_PKT_DATA_DISPLAYMATRIX);
            if (psd) {
                displaymatrix = (const int32_t *)psd->data;
            }
        }
        double theta = 0;
        if (displaymatrix) {
            theta = -round(av_display_rotation_get(displaymatrix));
            if (std::isnan(theta)) theta = 0;
        }
        theta -= 360 * floor(theta / 360 + 0.9 / 360);

        auto insert_filter = [&](const char *name, const char *fargs) -> bool {
            AVFilterContext *filt = NULL;
            if (avfilter_graph_create_filter(&filt, avfilter_get_by_name(name), name, fargs, NULL, graph) < 0) {
                av_log(NULL, AV_LOG_ERROR, "Cannot create %s filter\n", name);
                return false;
            }
            if (avfilter_link(filt_input, 0, filt, 0) != 0) {
                return false;
            }
            filt_input = filt;
            return true;
        };

        if (displaymatrix) {
            av_log(NULL, AV_LOG_INFO, "video rotation %f\n", theta);
            bool ok = true;
            if (fabs(theta - 90) < 1.0) {
                ok = insert_filter("transpose", displaymatrix[3] > 0 ? "cclock_flip" : "clock");
            }
            else if (fabs(theta - 180) < 1.0) {
                if (displaymatrix[0] < 0)
                    ok = ok && insert_filter("hflip", NULL);
                if (displaymatrix[4] < 0)
                    ok = ok && insert_filter("vflip", NULL);
            }
            else if (fabs(theta - 270) < 1.0) {
                ok = insert_filter("transpose", displaymatrix[3] < 0 ? "clock_flip" : "cclock");
            }
            else if (fabs(theta) > 1.0) {
                char rotate_buf[64];
                snprintf(rotate_buf, sizeof(rotate_buf), "%f*PI/180", theta);
                ok = insert_filter("rotate", rotate_buf);
            }
            else if (displaymatrix[4] < 0) {
                ok = insert_filter("vflip", NULL);
            }
            if (!ok) {
                return false;
            }
        }
    }

    AVFilterContext *filt_setpts = NULL;
    char setpts_args[64] = {0};
    snprintf(setpts_args, sizeof(setpts_args), "PTS/%f", this->playback_rate);
    if (avfilter_graph_create_filter(&filt_setpts, avfilter_get_by_name("setpts"), "setpts", setpts_args, NULL, graph) < 0) {
        return false;
    }
    if (avfilter_link(filt_input, 0, filt_setpts, 0) != 0) {
        return false;
    }
    filt_input = filt_setpts;

    if (avfilter_link(filt_input, 0, *filt_out, 0) != 0)
    {
        return false;
    }
    return (avfilter_graph_config(graph, NULL) >= 0);
}

double Player::synchronize_video(AVFrame *src_frame, double pts, double frametime)
{
    double frame_delay;

    if (__builtin_isfinite(pts)) {
        /* if we have pts, set video clock to it */
        video.video_clock = pts;
    }
    /* update the video clock */
    frame_delay = frametime;
    /* if we are repeating a frame, adjust clock accordingly */
    frame_delay += src_frame->repeat_pict * (frame_delay * 0.5);
    video.video_clock += frame_delay;
    return video.video_clock;
}

int video_thread(Player *is)
{
    av_log(NULL, AV_LOG_INFO, "video_thread start\n");
    AVPacket packet = { 0 }, *inpkt = &packet;
    AVCodecContext *video_ctx = is->video.video_ctx.get();
    AVFrame frame = { 0 }, *inframe = &frame;
    std::shared_ptr<AVFilterGraph> graph(avfilter_graph_alloc(), [](AVFilterGraph *ptr) { avfilter_graph_free(&ptr); });
    AVFilterContext *filt_out = NULL, *filt_in = NULL;
    int last_w = 0;
    int last_h = 0;
    AVPixelFormat last_format = (AVPixelFormat)-2;
    int64_t last_serial = 0, serial = 0;
    is->video.pictq_active_serial = 0;
    AVRational frame_rate = av_guess_frame_rate(is->pFormatCtx, is->video.video_st, NULL);
    struct stream_param *stream = (struct stream_param *)is->param;
    AVRational timebase = AV_TIME_BASE_Q;
    int64_t prevframe_pts = AV_NOPTS_VALUE;
    double last_playback_rate = 1.0;

    switch (is->video.video_ctx->codec_id)
    {
        case AV_CODEC_ID_MJPEG:
        case AV_CODEC_ID_MJPEGB:
        case AV_CODEC_ID_LJPEG:
            is->video.deinterlace = false;
            break;
        default:
            is->video.deinterlace = true;
            break;
    }

    av_log(NULL, AV_LOG_INFO, "video_thread read loop\n");
    std::deque<double> lastpts;
    double pts;
    double prevpts = std::nan("");
    while (true) {
        if (is->playback_rate > 2.0) {
            video_ctx->skip_frame = AVDISCARD_BIDIR;
        } else {
            video_ctx->skip_frame = AVDISCARD_DEFAULT;
        }

        if (is->video.video_eof) {
            while (is->video.videoq.get(inpkt, 1) == 0)
                ;
        }
        else if (is->video.videoq.get(inpkt, 1) < 0) {
            // means we quit getting packets
            av_log(NULL, AV_LOG_INFO, "video Quit\n");
            is->video.video_eof = true;
            goto finish;
        }
        if (is->IsQuit())
            goto finish;

        if(inpkt && inpkt->data) {
            if (strcmp((char *)inpkt->data, FLUSH_STR) == 0) {
                av_log(NULL, AV_LOG_INFO, "video buffer flush\n");
                avcodec_flush_buffers(video_ctx);
                is->video.video_eof = false;
                serial = av_gettime();
                is->video.pictq_active_serial = serial;
                packet = { 0 };
                inpkt = &packet;
                prevframe_pts = AV_NOPTS_VALUE;
                continue;
            }
            if (strcmp((char *)inpkt->data, ABORT_STR) == 0) {
                av_log(NULL, AV_LOG_INFO, "video buffer ABORT\n");
                is->video.video_eof = true;
                goto finish;
            }
            if (strcmp((char *)inpkt->data, EOF_STR) == 0) {
                av_log(NULL, AV_LOG_INFO, "video buffer EOF\n");
                inpkt = NULL;
            }
        }
        if(inpkt) {
            timebase = inpkt->time_base;
        }

        // send packet to codec context
        if (avcodec_send_packet(video_ctx, inpkt) >= 0) {
            if (inpkt) av_packet_unref(inpkt);

            // Decode video frame
            int ret;
            while ((ret = avcodec_receive_frame(video_ctx, inframe)) >= 0 || ret == AVERROR_EOF) {
                if (ret == AVERROR_EOF){
                    av_log(NULL, AV_LOG_INFO, "video EOF\n");
                    inframe = NULL;
                }

                if (inframe) {
                    if (frame.width != last_w ||
                        frame.height != last_h ||
                        frame.format != last_format ||
                        last_serial != serial ||
                        last_playback_rate != is->playback_rate) {
                        graph = std::shared_ptr<AVFilterGraph>(avfilter_graph_alloc(), [](AVFilterGraph *ptr) { avfilter_graph_free(&ptr); });
                        if (!is->Configure_VideoFilter(&filt_in, &filt_out, &frame, graph.get())) {
                            is->Quit();
                            goto failed;
                        }
                        last_w = frame.width;
                        last_h = frame.height;
                        last_format = (AVPixelFormat)frame.format;
                        last_serial = serial;
                        last_playback_rate = is->playback_rate;
                        is->video.video_srcheight = is->video.video_ctx->height;
                        is->video.video_srcwidth = is->video.video_ctx->width;
                        is->video.video_SAR = is->video.video_ctx->sample_aspect_ratio;
                    }
                }


                if (inframe && av_buffersrc_write_frame(filt_in, inframe) < 0)
                    goto failed;

                if (inframe) av_frame_unref(inframe);
                if (!filt_out) break;
                while (av_buffersink_get_frame_flags(filt_out, inframe, 0) >= 0) {
                    prevframe_pts = frame.pts;

                    int64_t pts_t;
                    if ((pts_t = frame.best_effort_timestamp) != AV_NOPTS_VALUE) {
                        //av_log(NULL, AV_LOG_INFO, "video pts %lld\n", pts_t);
                        pts = pts_t * av_q2d(timebase);
                        pts -= av_q2d(AV_TIME_BASE_Q) * ((is->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : is->pFormatCtx->start_time);
                        //av_log(NULL, AV_LOG_INFO, "video time %f\n", pts);

                        if (!__builtin_isfinite(is->video.video_clock_start)) {
                            is->video.video_clock_start = pts;
                        }
                    }
                    else {
                        pts = std::nan("");
                    }

                    if (__builtin_isfinite(stream->play_duration) && is->sync_type == Player::sync_timer) {
                        if (pts - is->video.video_clock_start > stream->play_duration) {
                            is->Quit();
                        }
                    }

                    if (__builtin_isfinite(pts)) {
                        lastpts.push_back(pts);
                    }

                    if (fabs(prevpts - pts) < 1.0e-6) {
                        if (lastpts.size() > 1) {
                            double p = lastpts.front();
                            double dpts = 0;
                            for (auto i : lastpts) {
                                dpts += i - p;
                                p = i;
                            }
                            dpts /= (lastpts.size() - 1);

                            pts += dpts;
                        }
                    }
                    if (__builtin_isfinite(pts))
                        prevpts = pts;
                    if (lastpts.size() > 30)
                        lastpts.pop_front();

                    frame_rate = filt_out->inputs[0]->time_base;
                    pts = is->synchronize_video(inframe, pts, av_q2d(frame_rate));
                    if(is->sync_type != Player::sync_source::sync_audio || !is->audio.audio_fin) {
                        if (is->queue_picture(inframe, pts) < 0) {
                            av_frame_unref(inframe);
                            goto finish;
                        }
                    }
                    av_frame_unref(inframe);
                } //while(av_buffersink_get_frame)

                if (!inframe) {
                    goto finish;
                }
            } //while(avcodec_receive_frame)

            av_frame_unref(&frame);
        } //if(avcodec_send_packet)
        else {
            if (inpkt) av_packet_unref(inpkt);
        }

        if (!inframe) {
            is->video.video_eof = true;
        }
    }//while(true)
    failed:
    av_log(NULL, AV_LOG_INFO, "video_thread failed\n");

    finish:
    av_log(NULL, AV_LOG_INFO, "video_thread end\n");
    is->video.video_fin = true;
    return 0;
}

int Player::queue_picture(AVFrame *pFrame, double pts)
{
    /* wait until we have space for a new pic */
    {
        std::unique_lock<std::mutex> lk(video.pictq_mutex);
        video.pictq_cond.wait(lk, [this] { return IsQuit() || video.pictq_size < VIDEO_PICTURE_QUEUE_SIZE; });
    }
    if (IsQuit())
        return -1;

    // windex is set to 0 initially
    VideoPicture *vp = &video.pictq[video.pictq_windex];

    av_frame_unref(vp->frame);
    if (av_frame_ref(vp->frame, pFrame) < 0) {
        return -1;
    }

    vp->pts = pts;
    vp->serial = video.pictq_active_serial;
    // use the filtered frame size (it differs from the decoder size when rotated)
    vp->width = pFrame->width;
    vp->height = pFrame->height;

    double sar = av_q2d(pFrame->sample_aspect_ratio);
    if (sar <= 0.0) sar = 1.0;
    vp->aspect_ratio = (float)((pFrame->width * sar) / pFrame->height);

    std::unique_lock<std::mutex> lk(video.pictq_mutex);
    if (++video.pictq_windex == VIDEO_PICTURE_QUEUE_SIZE) {
        video.pictq_windex = 0;
    }
    video.pictq_size++;
    return 0;
}

int video_present_thread(Player *is)
{
    av_log(NULL, AV_LOG_INFO, "video_present_thread start\n");
    struct stream_param *param = (struct stream_param *)is->param;
    bool waiting = false;

    while (!is->IsQuit()) {
        if (is->pause) {
            av_usleep(250*1000);
            continue;
        }

        if (is->video.pictq_size == 0) {
            if(is->video.video_fin) {
                break;
            }
            if(__builtin_isfinite(is->video.frame_last_pts)) {
                if(!waiting && (double)av_gettime() / 1000000.0 - is->video.frame_last_tic > 1) {
                    waiting = true;
                    param->wait_start(param->stream);
                }
            }
            else if(!waiting) {
                waiting = true;
                param->wait_start(param->stream);
            }
            av_usleep(15*1000);
            continue;
        }

        VideoPicture *vp = &is->video.pictq[is->video.pictq_rindex];
        //printf("pts:%f\n", vp->pts);
        if(!vp->frame || !vp->frame->data[0]) {
            if(!waiting) {
                waiting = true;
                param->wait_start(param->stream);
            }
            av_usleep(15*1000);
            continue;
        }
        if (vp->serial < is->video.pictq_active_serial) {
            vp = is->next_picture_queue();
            is->video.frame_last_pts = std::nan("");
            is->video.frame_prev_pts = std::nan("");
            is->video.frame_last_clock = std::nan("");
            is->video.frame_pts_offset = 0;
            continue;
        }
        if(!vp->frame || !vp->frame->data[0]) {
            if(!waiting) {
                waiting = true;
                param->wait_start(param->stream);
            }
            av_usleep(15*1000);
            continue;
        }

        if (!__builtin_isfinite(is->get_master_clock())) {
            av_usleep(15*1000);
            continue;
        }

        if(__builtin_isfinite(is->video.frame_prev_pts) && is->video.frame_prev_pts > vp->pts + 5 * std::max(1.0, is->playback_rate)) {
            is->video.frame_pts_offset = 0;
            is->video.frame_last_pts = std::nan("");
            is->video.frame_prev_pts = vp->pts;
            is->video.frame_last_clock = is->get_master_clock();
            is->video_display(vp);
            is->video.frame_last_tic = (double)av_gettime() / 1000000.0;
            is->next_picture_queue();
            continue;
        }
        is->video.frame_prev_pts = vp->pts;

        if(!__builtin_isfinite(is->video.frame_last_pts) || is->video.frame_last_pts < vp->pts + param->latency) {
            is->video.frame_last_pts = vp->pts + param->latency + is->video.frame_pts_offset;
        }
        double diff = is->video.frame_last_pts - is->get_master_clock();
        if(!__builtin_isfinite(is->video.frame_last_clock)) {
            is->video.frame_last_clock = is->get_master_clock();
        }
        else if(is->video.frame_last_clock > is->get_master_clock() + 5 * std::max(1.0, is->playback_rate)) {
            is->video.frame_last_clock = is->get_master_clock();
            is->video.frame_pts_offset = -diff;
            is->video_display(vp);
            is->video.frame_last_tic = (double)av_gettime() / 1000000.0;
            is->next_picture_queue();
            continue;
        }
        is->video.frame_last_clock = is->get_master_clock();

        if (diff < 0) {
            auto target_diff = diff;
            auto prev_pts = vp->pts;
            while (is->video.pictq_size > 1 && target_diff < 0) {
                vp = is->next_picture_queue();
                target_diff += vp->pts - prev_pts;
                prev_pts = vp->pts;
            }
            is->next_picture_queue();
            continue;
        }

        double start_clock = is->get_master_clock();
        auto start_tic = av_gettime();
        while(!is->IsQuit()) {
            if(vp->serial < is->video.pictq_active_serial) {
                is->next_picture_queue();
                is->video.frame_last_pts = std::nan("");
                is->video.frame_prev_pts = std::nan("");
                is->video.frame_last_clock = std::nan("");
                is->video.frame_pts_offset = 0;
                goto outer_continue;
            }
            if(!__builtin_isfinite(is->get_master_clock())
               || start_clock > is->get_master_clock()) {
                is->next_picture_queue();
                goto outer_continue;
            }
            if(is->pause) {
                goto outer_continue;
            }
            if((double)(av_gettime() - start_tic) / 1000000.0 > diff) {
                break;
            }
            double delay = is->video.frame_last_pts - is->get_master_clock();
            //printf("delay:%f\n",delay);
            if (delay > AV_SYNC_THRESHOLD) {
                //printf("wait:%f\n", delay);
                av_usleep(std::min(delay - AV_SYNC_THRESHOLD, 1.0) * 1000000);
            }
            else {
                break;
            }
            if(is->pause) {
                continue;
            }
        }

        if(is->seek_req_type == Player::seek_type_none) {
            if(is->seek_done == AV_NOPTS_VALUE && waiting) {
                waiting = false;
                param->wait_stop(param->stream);
            }
            if(is->seek_done != AV_NOPTS_VALUE && is->seek_done < av_gettime()) {
                is->seek_done = AV_NOPTS_VALUE;
                struct stream_param *stream = (struct stream_param *)is->param;
                stream->wait_stop(stream->stream);
                waiting = false;
            }
        }
        is->video_display(vp);
        is->video.frame_last_tic = (double)av_gettime() / 1000000.0;
        is->next_picture_queue();

        outer_continue: ;
    }

    av_log(NULL, AV_LOG_INFO, "video_present_thread finish\n");
    return 0;
}

void Player::video_display(VideoPicture *vp)
{
    if (vp->frame && vp->frame->data[0]) {
        subtitle_display(vp);
        struct stream_param *stream = (struct stream_param *)param;
        double clock = get_master_clock();
        while (clock > 0x1FFFFFFFF / 90000.0) {
            clock -= 0x1FFFFFFFF / 90000.0;
        }
        //av_log(NULL, AV_LOG_INFO, "video clock %f\n", clock);
        if(seek_req_type == seek_type_none) {
            if(__builtin_isfinite(prev_video_pts)) {
                if(__builtin_isfinite(anchor_video_pts)) {
                    if(fabs(prev_video_pts - clock) > 3) {
                        anchor_video_offset += prev_video_pts - anchor_video_pts - clock;
                        anchor_video_pts = clock;
                    }
                }
                else if(__builtin_isfinite(clock)) {
                    anchor_video_pts = clock;
                }
            }
        }
        prev_video_pts = clock;
        if(__builtin_isfinite(anchor_video_pts)) {
            clock += anchor_video_offset;
            clock -= anchor_video_pts;
        }
        //av_log(NULL, AV_LOG_INFO, "video clock %f, offset %f, anchor %f\n", clock, anchor_video_offset, anchor_video_pts);
        if (sync_type != sync_audio && __builtin_isfinite(clock)) {
            current_clock = clock;
        }
        stream->draw_pict(stream->stream, vp->frame->data, vp->width, vp->height, vp->aspect_ratio, vp->frame->linesize, clock);
    }
}

VideoPicture *Player::next_picture_queue()
{
    if(video.pictq_size <= 0) {
        return &video.pictq[video.pictq_rindex];
    }

    if (++video.pictq_rindex == VIDEO_PICTURE_QUEUE_SIZE) {
        video.pictq_rindex = 0;
    }
    std::unique_lock<std::mutex> lk(video.pictq_mutex);
    video.pictq_size--;
    video.pictq_cond.notify_one();
    return &video.pictq[video.pictq_rindex];
}

void Player::destory_pictures()
{
    std::unique_lock<std::mutex> lk(video.pictq_mutex);
    for (VideoPicture *p = video.pictq; p < &video.pictq[VIDEO_PICTURE_QUEUE_SIZE]; p++) {
        if (p == &video.pictq[video.pictq_windex]) continue;
        p->free();
        p->pts = 0;
    }
    video.pictq_size = 1;
    video.pictq_cond.notify_one();
}

double Player::get_master_clock()
{
    if(sync_type == sync_audio) {
        return audio_clock_base + (av_gettime() - audio_last_call) / 1000000.0;
    }
    else if(sync_type == sync_timer) {
        return (av_gettime() - master_clock_start) / 1000000.0 + master_clock_offset;
    }
    return (av_gettime() - master_clock_start) / 1000000.0 + master_clock_offset;
}

double Player::get_duration()
{
    if(!pFormatCtx){
        return 0;
    }

    double duration = 0.0;
    if (pFormatCtx->duration) {
        duration = pFormatCtx->duration / 1000000.0;
    }
    else if (video.videoStream >= 0 && pFormatCtx->streams[video.videoStream]->duration) {
        duration = pFormatCtx->streams[video.videoStream]->duration / av_q2d(pFormatCtx->streams[video.videoStream]->time_base);
    }
    else if (audio.audioStream >= 0 && pFormatCtx->streams[audio.audioStream]->duration) {
        duration = pFormatCtx->streams[audio.audioStream]->duration / av_q2d(pFormatCtx->streams[audio.audioStream]->time_base);
    }
    return duration;
}

double Player::load_sound(float *buffer, int num_packet)
{
    int ch = audio.ch_layout.nb_channels;
    if(pause || seek_req_type != seek_type_none || seek_done != AV_NOPTS_VALUE) {
        memset(buffer, 0, sizeof(float)*num_packet*ch);
        audio_last_call = av_gettime();
        audio_clock_base = audio.pts_base - (double)(audio.write_idx - audio.read_idx) * playback_rate / audio.sample_rate;
        double clock = audio_clock_base;
        while (clock > 0x1FFFFFFFF / 90000.0) {
            clock -= 0x1FFFFFFFF / 90000.0;
        }
        if(__builtin_isfinite(anchor_sound_pts)) {
            clock += anchor_sound_offset;
            clock -= anchor_sound_pts;
        }
        return clock;
    }

    double clock;
    int offset = audio.read_idx % audio.buf_length;
    if(audio.read_idx + num_packet >= audio.write_idx) {
        memset(buffer, 0, sizeof(float)*num_packet*ch);
        auto fixlen = (long long)audio.write_idx - audio.read_idx;
        if(offset + fixlen > audio.buf_length) {
            int len = audio.buf_length - offset;
            memcpy(buffer, &audio.audio_wav[offset*ch], sizeof(float)*len*ch);
            audio.read_idx += len;
            // wrap-arround
            fixlen -= len;
            memcpy(&buffer[len*ch], audio.audio_wav, sizeof(float)*fixlen*ch);
            audio.read_idx += fixlen;
        }
        else {
            memcpy(buffer, &audio.audio_wav[offset*ch], sizeof(float)*fixlen*ch);
            audio.read_idx += fixlen;
        }
        {
            std::unique_lock<std::mutex> lk(audio.audio_mutex);
            audio.cond_full.notify_one();
            audio_last_call = av_gettime();
            audio_clock_base = audio.pts_base - (double)(audio.write_idx - audio.read_idx) * playback_rate / audio.sample_rate;
        }
        clock = audio_clock_base;
        while (clock > 0x1FFFFFFFF / 90000.0) {
            clock -= 0x1FFFFFFFF / 90000.0;
        }
    }
    else {
        if(offset + num_packet > audio.buf_length) {
            int len = audio.buf_length - offset;
            memcpy(buffer, &audio.audio_wav[offset*ch], sizeof(float)*len*ch);
            audio.read_idx += len;
            // wrap-arround
            num_packet -= len;
            memcpy(&buffer[len*ch], audio.audio_wav, sizeof(float)*num_packet*ch);
            audio.read_idx += num_packet;
        }
        else {
            memcpy(buffer, &audio.audio_wav[offset*ch], sizeof(float)*num_packet*ch);
            audio.read_idx += num_packet;
        }
        {
            std::unique_lock<std::mutex> lk(audio.audio_mutex);
            audio.cond_full.notify_one();
            audio_last_call = av_gettime();
            audio_clock_base = audio.pts_base - (double)(audio.write_idx - audio.read_idx) * playback_rate / audio.sample_rate;
        }
        clock = audio_clock_base;
        while (clock > 0x1FFFFFFFF / 90000.0) {
            clock -= 0x1FFFFFFFF / 90000.0;
        }
    }

    //av_log(NULL, AV_LOG_INFO, " sound clock %f\n", clock);
    if(seek_req_type == seek_type_none) {
        if(__builtin_isfinite(prev_sound_pts)) {
            if(__builtin_isfinite(anchor_sound_pts)) {
                if(fabs(prev_sound_pts - clock) > 5 * std::max(1.0, playback_rate)) {
                    anchor_sound_offset += prev_sound_pts - anchor_sound_pts - clock;
                    anchor_sound_pts = clock;
                }
            }
            else {
                anchor_sound_pts = clock;
            }
        }
    }
    prev_sound_pts = clock;
    if(__builtin_isfinite(anchor_sound_pts)) {
        clock += anchor_sound_offset;
        clock -= anchor_sound_pts;
    }
    //av_log(NULL, AV_LOG_INFO, " sound clock %f, offset %f, anchor %f\n", clock, anchor_sound_offset, anchor_sound_pts);

    struct stream_param *stream = (struct stream_param *)param;
    if (stream && __builtin_isfinite(stream->play_duration)) {
        double s = 0;
        if (__builtin_isfinite(stream->start_skip)) {
            s = stream->start_skip;
        }
        if (clock - s > stream->play_duration) {
            Quit();
        }
    }

    if (sync_type == sync_audio && __builtin_isfinite(clock)) {
        current_clock = clock;
    }
    return clock;
}

static inline
int cmp_audio_fmts(enum AVSampleFormat fmt1, int64_t channel_count1,
                   enum AVSampleFormat fmt2, int64_t channel_count2)
{
    /* If channel count == 1, planar and non-planar formats are the same */
    if (channel_count1 == 1 && channel_count2 == 1)
        return av_get_packed_sample_fmt(fmt1) != av_get_packed_sample_fmt(fmt2);
    else
        return channel_count1 != channel_count2 || fmt1 != fmt2;
}

void audio_thread(Player *is)
{
    av_log(NULL, AV_LOG_INFO, "audio_thread start\n");
    is->sync_type = Player::sync_audio;
    is->audio.audio_fin = false;
    AVCodecContext *aCodecCtx = is->audio.audio_ctx.get();
    AVPacket pkt = { 0 }, *inpkt = &pkt;
    AVFrame audio_frame_in = { 0 }, *inframe = &audio_frame_in;
    AVFrame audio_frame_out = { 0 };
    std::shared_ptr<AVFilterGraph> graph(avfilter_graph_alloc(), [](AVFilterGraph *ptr) { avfilter_graph_free(&ptr); });
    AVFilterContext *filt_out = NULL, *filt_in = NULL;
    struct stream_param *stream = (struct stream_param *)is->param;
    AVRational timebase = AV_TIME_BASE_Q;
    double head_pts = std::nan("");
    double last_playback_rate = 1.0;
    ebur128_state* ebu_state = nullptr;
    double current_gain = 1.0;
    const double target_lufs = -16.0;

    while(true) {
        int ret;
        if (inpkt) {
            if ((ret = is->audio.audioq.get(inpkt, 1)) < 0) {
                av_log(NULL, AV_LOG_INFO, "audio Quit\n");
                goto quit_audio;
            }
            if (is->audio.audio_eof == Player::AudioInfo::audio_eof_enum::playing && ret == 0) {
                continue;
            }
            if(inpkt->data) {
                if (strcmp((char *)inpkt->data, FLUSH_STR) == 0) {
                    av_log(NULL, AV_LOG_INFO, "audio buffer flush\n");
                    avcodec_flush_buffers(aCodecCtx);
                    is->clear_soundbuffer();
                    is->audio.audio_filter_src.freq = 0;
                    pkt = { 0 };
                    inpkt = &pkt;
                    continue;
                }
                if (strcmp((char *)inpkt->data, EOF_STR) == 0) {
                    av_log(NULL, AV_LOG_INFO, "audio buffer EOF\n");
                    is->audio.audio_eof = Player::AudioInfo::audio_eof_enum::input_eof;
                }
                if (strcmp((char *)inpkt->data, ABORT_STR) == 0) {
                    av_log(NULL, AV_LOG_INFO, "audio buffer ABORT\n");
                    is->audio.audio_eof = Player::AudioInfo::audio_eof_enum::eof;
                    goto quit_audio;
                }
            }
        }
        if (is->audio.audio_eof >= Player::AudioInfo::audio_eof_enum::input_eof) {
            inpkt = NULL;
            if (is->audio.audio_eof == Player::AudioInfo::audio_eof_enum::output_eof) {
                is->audio.audio_eof = Player::AudioInfo::audio_eof_enum::eof;
                av_log(NULL, AV_LOG_INFO, "audio EOF\n");
                goto quit_audio;
            }
        }
        if(inpkt) {
            timebase = inpkt->time_base;
        }

        // send packet to codec context
        ret = avcodec_send_packet(aCodecCtx, inpkt);
        if (ret >= 0 || (is->audio.audio_eof == Player::AudioInfo::audio_eof_enum::input_eof && ret == AVERROR_EOF)) {
            if (inpkt) av_packet_unref(inpkt);

            // Decode audio frame
            while ((ret = avcodec_receive_frame(aCodecCtx, inframe)) >= 0 || ret == AVERROR_EOF) {
                if (ret == AVERROR_EOF)
                    inframe = NULL;

                if (inframe) {
                    auto dec_channel_layout = inframe->ch_layout;
                    bool reconfigure =
                            cmp_audio_fmts(is->audio.audio_filter_src.fmt, is->audio.audio_filter_src.channels,
                                           (enum AVSampleFormat)inframe->format, inframe->ch_layout.nb_channels) ||
                            av_channel_layout_compare(&is->audio.audio_filter_src.ch_layout, &dec_channel_layout) != 0 ||
                            is->audio.audio_filter_src.freq != inframe->sample_rate ||
                            last_playback_rate != is->playback_rate;

                    if (reconfigure) {
                        av_log(NULL, AV_LOG_INFO, "audio reconfigure\n");
                        is->audio.audio_filter_src.fmt = (enum AVSampleFormat)inframe->format;
                        is->audio.audio_filter_src.channels = inframe->ch_layout.nb_channels;
                        is->audio.audio_filter_src.ch_layout = dec_channel_layout;
                        is->audio.audio_filter_src.freq = inframe->sample_rate;

                        graph = std::shared_ptr<AVFilterGraph>(avfilter_graph_alloc(), [](AVFilterGraph *ptr) { avfilter_graph_free(&ptr); });
                        if (!is->configure_audio_filters(&filt_in, &filt_out, graph.get(), is->audio.audio_filter_src))
                            goto failed_audio;
                        last_playback_rate = is->playback_rate;
                    }
                }

                if (!filt_in || !filt_out)
                    goto failed_audio;

                if (av_buffersrc_add_frame(filt_in, inframe) < 0) {
                    av_log(NULL, AV_LOG_INFO, "audio av_buffersrc_add_frame() failed\n");
                    goto failed_audio;
                }

                if (inframe) av_frame_unref(inframe);
                while ((ret = av_buffersink_get_frame(filt_out, &audio_frame_out)) >= 0) {
                    auto pts_t = audio_frame_out.best_effort_timestamp;
                    double pts = std::nan("");
                    if (pts_t != AV_NOPTS_VALUE) {
                        pts = av_q2d(timebase)*pts_t;
                        pts -= av_q2d(AV_TIME_BASE_Q) * ((is->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : is->pFormatCtx->start_time);
                    }
                    //av_log(NULL, AV_LOG_INFO, "audio time %f\n", pts);

                    float *audio_buf = (float *)audio_frame_out.data[0];
                    int out_samples = audio_frame_out.nb_samples;
                    int ch = audio_frame_out.ch_layout.nb_channels;
                    int sample_rate = audio_frame_out.sample_rate;

                    if (is->loudnorm) {
                        if (!ebu_state || (int)ebu_state->samplerate != sample_rate || (int)ebu_state->channels != ch) {
                            if (ebu_state) { ebur128_destroy(&ebu_state); }
                            ebu_state = ebur128_init(ch, sample_rate, EBUR128_MODE_S);
                        }

                        if (ebu_state) {
                            ebur128_add_frames_float(ebu_state, audio_buf, out_samples);

                            double loudness = -70.0;
                            ebur128_loudness_shortterm(ebu_state, &loudness);

                            if (loudness < -60.0) loudness = -60.0;
                            double target_gain = 1.0;
                            if(loudness > -45.0) {
                                target_gain = pow(10.0, (target_lufs - loudness) / 20.0);
                                if (target_gain > 5.0) target_gain = 5.0;

                                if (target_gain < current_gain) {
                                    current_gain = current_gain * 0.2 + target_gain * 0.8;
                                } else {
                                    current_gain = current_gain * 0.99 + target_gain * 0.01;
                                }
                            }
                            else {
                                current_gain = current_gain * 0.995 + target_gain * 0.005;
                            }
                        }
                    } else {
                        if (ebu_state) {
                            ebur128_destroy(&ebu_state);
                            ebu_state = nullptr;
                        }

                        current_gain = current_gain * 0.95 + 1.0 * 0.05;
                    }

                    float max_peak = 0.0f;
                    float sum_squares[32] = {0.0f};

                    for (int i = 0; i < out_samples; i++) {
                        for (int c = 0; c < ch; c++) {
                            float abs_sample = fabs(audio_buf[i * ch + c]);
                            if (abs_sample > max_peak) max_peak = abs_sample;
                            if(c < 32) {
                                sum_squares[c] += abs_sample * abs_sample;
                            }
                        }
                    }

                    float current_rms = 0.0f;
                    for (int c = 0; c < std::min(ch, 32); c++) {
                        float ch_rms = sqrt(sum_squares[c] / out_samples);
                        if (ch_rms > current_rms) {
                            current_rms = ch_rms;
                        }
                    }

                    float comfort_rms_limit = 0.25f;
                    if (current_rms * current_gain > comfort_rms_limit) {
                        float comfort_gain = comfort_rms_limit / current_rms;
                        if (comfort_gain < current_gain) {
                            current_gain = comfort_gain;
                        }
                    }

                    if (max_peak * current_gain > 0.95f) {
                        float safe_gain = 0.95f / max_peak;
                        if (safe_gain < current_gain) {
                            current_gain = safe_gain;
                        }
                    }

                    if (fabs(current_gain - 1.0) > 0.01) {
                        for (int i = 0; i < out_samples * ch; i++) {
                            float sample = audio_buf[i] * (float)current_gain;

                            if (sample > 1.0f) sample = 1.0f;
                            else if (sample < -1.0f) sample = -1.0f;

                            audio_buf[i] = sample;
                        }
                    }

                    {
                        std::unique_lock<std::mutex> lk(is->audio.audio_mutex);
                        is->audio.cond_full.wait(lk, [is, out_samples] { return is->IsQuit() || is->audio.write_idx + out_samples < is->audio.read_idx + is->audio.buf_length; });

                        if (is->IsQuit()) {
                            goto quit_audio;
                        }

                        int ch = is->audio.ch_layout.nb_channels;
                        int offset = is->audio.write_idx % is->audio.buf_length;
                        if(offset + out_samples > is->audio.buf_length) {
                            int len = is->audio.buf_length - offset;
                            memcpy(&is->audio.audio_wav[offset*ch], audio_buf, sizeof(float)*len*ch);
                            // wrap-arround
                            is->audio.write_idx += len;
                            out_samples -= len;
                            memcpy(is->audio.audio_wav, &audio_buf[len*ch], sizeof(float)*out_samples*ch);
                            is->audio.write_idx += out_samples;
                        }
                        else {
                            memcpy(&is->audio.audio_wav[offset*ch], audio_buf, sizeof(float)*out_samples*ch);
                            is->audio.write_idx += out_samples;
                        }
                        if(__builtin_isfinite(pts)) {
                            is->audio.pts_base = pts;
                            head_pts = pts;
                        }
                    }
                    av_frame_unref(&audio_frame_out);
                }//while(av_buffersink_get_frame)

                if (ret == AVERROR_EOF) {
                    is->audio.audio_eof = Player::AudioInfo::audio_eof_enum::output_eof;
                    av_log(NULL, AV_LOG_INFO, "audio output EOF\n");
                }

                if(!inframe) {
                    goto quit_audio;
                }
            }//while(avcodec_receive_frame)
        } //if (avcodec_send_packet)
        else {
            if(inpkt) av_packet_unref(inpkt);
        }

        if (is->IsQuit()) {
            goto quit_audio;
        }
    }//while(true)
    failed_audio:
    av_log(NULL, AV_LOG_INFO, "audio_thread failed\n");
    is->setPause(stream->sound_stop(stream->stream) != 1);
    quit_audio:
    av_log(NULL, AV_LOG_INFO, "audio_thread loop end\n");
    if (ebu_state) {
        ebur128_destroy(&ebu_state);
        ebu_state = nullptr;
    }
    if(!__builtin_isfinite(stream->play_duration)) {
        while(!is->IsQuit()) {
            if(is->audio_clock_base < head_pts) {
                av_usleep(10*1000);
            }
            else {
                break;
            }
        }
    }
    is->audio.audioq.clear();
    is->audio.audio_fin = true;
    av_log(NULL, AV_LOG_INFO, "audio_thread end\n");
}

bool Player::configure_audio_filters(AVFilterContext **filt_in, AVFilterContext **filt_out, AVFilterGraph *graph, const AudioInfo::AudioParams &audio_filter_src)
{
    char asrc_args[256] = { 0 };
    AVFilterContext *filt_asrc = NULL, *filt_asink = NULL;
    AVBPrint bp;

    if (!graph) return false;

    av_bprint_init(&bp, 0, AV_BPRINT_SIZE_AUTOMATIC);
    av_channel_layout_describe_bprint(&audio_filter_src.ch_layout, &bp);

    snprintf(asrc_args, sizeof(asrc_args),
             "sample_rate=%d:sample_fmt=%s:time_base=%d/%d:channel_layout=%s",
             audio_filter_src.freq, av_get_sample_fmt_name(audio_filter_src.fmt),
             1, audio_filter_src.freq, bp.str);

    if (avfilter_graph_create_filter(&filt_asrc,
                                     avfilter_get_by_name("abuffer"), "ffplay_abuffer",
                                     asrc_args, NULL, graph) < 0)
        return false;

    AVFilterContext *filt_atempo = NULL;
    char atempo_args[32] = { 0 };
    // ※ atempo limits 0.5 to 100.0
    snprintf(atempo_args, sizeof(atempo_args), "%f", this->playback_rate);
    if (avfilter_graph_create_filter(&filt_atempo, avfilter_get_by_name("atempo"), "atempo", atempo_args, NULL, graph) < 0)
        return false;

    filt_asink = avfilter_graph_alloc_filter(graph, avfilter_get_by_name("abuffersink"),
                                             "ffplay_abuffersink");
    if (!filt_asink) {
        return false;
    }

    if(av_opt_set(filt_asink, "sample_formats", "flt", AV_OPT_SEARCH_CHILDREN) < 0)
        return false;

    if(av_opt_set_array(filt_asink, "channel_layouts", AV_OPT_SEARCH_CHILDREN,
                        0, 1, AV_OPT_TYPE_CHLAYOUT, &audio.ch_layout) < 0)
        return false;

    if(av_opt_set_array(filt_asink, "samplerates", AV_OPT_SEARCH_CHILDREN,
                        0, 1, AV_OPT_TYPE_INT, &audio.sample_rate) < 0)
        return false;

    if(avfilter_init_dict(filt_asink, NULL) < 0)
        return false;

    if (avfilter_link(filt_asrc, 0, filt_atempo, 0) < 0)
        return false;
    if (avfilter_link(filt_atempo, 0, filt_asink, 0) < 0)
        return false;

    if(avfilter_graph_config(graph, NULL) < 0)
        return false;

    *filt_in = filt_asrc;
    *filt_out = filt_asink;
    av_bprint_finalize(&bp, NULL);
    return true;
}

void Player::clear_soundbuffer()
{
    std::unique_lock<std::mutex> lk(audio.audio_mutex);

    audio.read_idx = audio.write_idx = 0;
    memset(audio.audio_wav, 0, sizeof(float)*audio.buf_length*audio.ch_layout.nb_channels);
    audio.cond_full.notify_one();
    audio.pts_base = std::nan("");
}

void Player::seek(int64_t pos, int64_t bytepos)
{
    if(bytepos < 0) {
        seek_pos = pos + ((pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : pFormatCtx->start_time);
        seek_req_type = seek_type_pos;
    }
    else {
        seek_req_type = seek_type_byte;
        seek_pos = bytepos;
        anchor_sound_offset = (double)(pos) * av_q2d(AV_TIME_BASE_Q);
        anchor_video_offset = (double)(pos) * av_q2d(AV_TIME_BASE_Q);
        anchor_sound_pts = std::nan("");
        anchor_video_pts = std::nan("");
        prev_sound_pts = std::nan("");
        prev_video_pts = std::nan("");
    }
}

void Player::seek_chapter(int inc)
{
    if(inc > 0) {
        seek_req_type = seek_type_next;
        seek_pos = inc;
    }
    else if(inc < 0) {
        seek_req_type = seek_type_prev;
        seek_pos = inc;
    }
}

void Player::set_pause(bool pause_state)
{
    if(!param) return;
    struct stream_param *stream = (struct stream_param *)param;
    if(pause_state) {
        if(pause) return;

        setPause(stream->sound_stop(stream->stream) != 1);
    }
    else {
        if(!pause) return;
        setPause(stream->sound_play(stream->stream) != 1);

        video.frame_last_pts = std::nan("");
        video.frame_last_clock = std::nan("");
        video.frame_pts_offset = 0;
        video.frame_prev_pts = std::nan("");
        master_clock_offset = std::nan("");
    }
}

void Player::stream_cycle_channel(int codec_type)
{
    int start_index, old_index;
    int nb_streams = pFormatCtx->nb_streams;
    AVProgram *p = NULL;
    struct stream_param *stream = (struct stream_param *)param;

    if (codec_type == AVMEDIA_TYPE_VIDEO) {
        start_index = old_index = video.videoStream;
    }
    else if (codec_type == AVMEDIA_TYPE_AUDIO) {
        start_index = old_index = audio.audioStream;
    }
    else if (codec_type == AVMEDIA_TYPE_SUBTITLE) {
        start_index = old_index = subtitle.subtitleStream;
    }
    else {
        stream->wait_stop(stream->stream);
        return;
    }

    int stream_index = start_index;

    if (codec_type != AVMEDIA_TYPE_VIDEO && video.videoStream != -1) {
        p = av_find_program_from_stream(pFormatCtx, NULL, video.videoStream);
        if (p) {
            nb_streams = p->nb_stream_indexes;
            for (start_index = 0; start_index < nb_streams; start_index++)
                if (p->stream_index[start_index] == stream_index)
                    break;
            if (start_index == nb_streams)
                start_index = -1;
            stream_index = start_index;
        }
    }

    while (true) {
        if (++stream_index >= nb_streams)
        {
            if (codec_type == AVMEDIA_TYPE_SUBTITLE) {
                stream_index = -1;
                goto found;
            }
            if (start_index == -1)
            {
                if (p) p = NULL;
                else
                    break;
            }
            stream_index = 0;
        }
        if (stream_index == start_index)
        {
            if (p) p = NULL;
            else
                break;
        }
        auto st = pFormatCtx->streams[p ? p->stream_index[stream_index] : stream_index];
        if (st->codecpar->codec_type == codec_type) {
            /* check that parameters are OK */
            switch (codec_type) {
                case AVMEDIA_TYPE_AUDIO:
                    goto found;
                case AVMEDIA_TYPE_VIDEO:
                case AVMEDIA_TYPE_SUBTITLE:
                    goto found;
                default:
                    break;
            }
        }
    }
    stream->wait_stop(stream->stream);
    return;
    found:
    if (p && stream_index != -1)
        stream_index = p->stream_index[stream_index];

    if (old_index == stream_index){
        stream->wait_stop(stream->stream);
        return;
    }

    av_log(NULL, AV_LOG_INFO, "Stream Change %d -> %d\n", old_index, stream_index);

    if (codec_type == AVMEDIA_TYPE_VIDEO) {
        video.videoStream = -1;
    }
    else if (codec_type == AVMEDIA_TYPE_AUDIO) {
        audio.audioStream = -1;
    }
    else if (codec_type == AVMEDIA_TYPE_SUBTITLE) {
        subtitle.subtitleStream = -1;
    }
    else {
        stream->wait_stop(stream->stream);
        return;
    }
    stream_component_close(old_index);
    if(stream_index >= 0)
        stream_component_open(stream_index);
    int tp;
    std::string lng;
    if (codec_type == AVMEDIA_TYPE_VIDEO) {
        video.videoStream = stream_index;
        tp = 0;
        lng = (stream_index >= 0) ? video.language : "";
    }
    else if (codec_type == AVMEDIA_TYPE_AUDIO) {
        audio.audioStream = stream_index;
        tp = 1;
        lng = (stream_index >= 0) ? audio.language : "";
    }
    else if (codec_type == AVMEDIA_TYPE_SUBTITLE) {
        subtitle.subtitleStream = stream_index;
        tp = 2;
        lng = (stream_index >= 0) ? subtitle.language : "";
    }
    else {
        stream->wait_stop(stream->stream);
        return;
    }

    // fix others
    if (codec_type == AVMEDIA_TYPE_VIDEO && video.videoStream != -1) {
        stream_cycle_channel(AVMEDIA_TYPE_AUDIO);
        stream_cycle_channel(AVMEDIA_TYPE_SUBTITLE);
    }
    stream->change_lang(stream->stream, lng.c_str(), tp, stream_index);
    stream->initial_seek(stream->stream, current_clock - 3);
}

void Player::set_playback_rate(double rate) {
    if(rate < 0.5) rate = 0.5;
    if(rate > 100) rate = 100;
    playback_rate = rate;
    struct stream_param *stream = (struct stream_param *)param;
    stream->initial_seek(stream->stream, current_clock);
}

int subtitle_thread(Player *is)
{
    av_log(NULL, AV_LOG_INFO, "subtitle_thread start\n");
    AVPacket packet = { 0 }, *inpkt = &packet;
    SwsContext *sub_convert_ctx = nullptr;
    int64_t old_serial = 0;

    is->subtitle.subpictq_active_serial = av_gettime();
    while (!is->IsQuit()) {
        AVCodecContext *subtitle_ctx = is->subtitle.subtitle_ctx.get();
        if (is->subtitle.subtitleq.get(inpkt, 1) < 0) {
            // means we quit getting packets
            av_log(NULL, AV_LOG_INFO, "subtitle Quit\n");
            break;
        }
        retry:
        if(inpkt->data) {
            if (strcmp((char *)inpkt->data, FLUSH_STR) == 0) {
                av_log(NULL, AV_LOG_INFO, "subtitle buffer flush\n");
                avcodec_flush_buffers(subtitle_ctx);
                old_serial = 0;
                packet = { 0 };
                inpkt = &packet;
                continue;
            }
            if (strcmp((char *)inpkt->data, EOF_STR) == 0) {
                av_log(NULL, AV_LOG_INFO, "subtitle buffer EOF\n");
                while (!is->IsQuit() && is->subtitle.subtitleq.get(inpkt, 0) == 0)
                    av_usleep(15*1000);
                if (is->IsQuit()) break;
                goto retry;
            }
            if (strcmp((char *)inpkt->data, ABORT_STR) == 0) {
                av_log(NULL, AV_LOG_INFO, "subtitle buffer ABORT\n");
                break;
            }
        }

        int got_frame = 0;
        int ret;
        AVSubtitle sub;
        double pts = 0;
        pts = inpkt->pts * av_q2d(inpkt->time_base);
        pts -= av_q2d(AV_TIME_BASE_Q) * ((is->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : is->pFormatCtx->start_time);
        if ((ret = avcodec_decode_subtitle2(subtitle_ctx, &sub, &got_frame, inpkt)) < 0) {
            av_packet_unref(inpkt);
            char buf[AV_ERROR_MAX_STRING_SIZE];
            char *errstr = av_make_error_string(buf, AV_ERROR_MAX_STRING_SIZE, ret);
            av_log(NULL, AV_LOG_ERROR, "error avcodec_decode_subtitle2() %d %s\n", ret, errstr);
            return -1;
        }
        //av_log(NULL, AV_LOG_ERROR, "avcodec_decode_subtitle2() %d %d\n", ret, got_frame);
        av_packet_unref(inpkt);
        if (got_frame == 0) continue;

        //av_log(NULL, AV_LOG_INFO, "subtitle pts %lld\n", sub.pts);
        if (sub.pts != AV_NOPTS_VALUE) {
            pts = sub.pts * av_q2d(AV_TIME_BASE_Q);
            pts -= av_q2d(AV_TIME_BASE_Q) * ((is->pFormatCtx->start_time == AV_NOPTS_VALUE)? 0 : is->pFormatCtx->start_time);
        }
        // av_log(NULL, AV_LOG_INFO, "subtitle time %f\n", pts);
        std::shared_ptr<SubtitlePicture> sp(new SubtitlePicture);
        sp->pts = pts;
        sp->sub = sub;
        sp->sub.start_display_time = sp->sub.start_display_time / is->playback_rate;
        if(sp->sub.end_display_time != 0xffffffff) {
            sp->sub.end_display_time = sp->sub.end_display_time / is->playback_rate;
        }
        sp->serial = av_gettime();
        while (old_serial >= sp->serial) sp->serial++;
        old_serial = sp->serial;
        sp->subw = subtitle_ctx->width ? subtitle_ctx->width : is->video.video_ctx->width;
        sp->subh = subtitle_ctx->height ? subtitle_ctx->height : is->video.video_ctx->height;
        //av_log(NULL, AV_LOG_INFO, "subtitle format %d\n", sub.format);
        if(sub.format == 0) {
            for (size_t i = 0; i < sub.num_rects; i++) {
                uint8_t *data[4];
                int linesize[4];
                if (av_image_alloc(data, linesize, sub.rects[i]->w, sub.rects[i]->h, AV_PIX_FMT_RGBA, 16) < 0) {
                    av_log(NULL, AV_LOG_FATAL, "Cannot allocate subtitle data\n");
                    return -1;
                }
                sub_convert_ctx = sws_getCachedContext(sub_convert_ctx,
                                                            sub.rects[i]->w, sub.rects[i]->h, AV_PIX_FMT_PAL8,
                                                            sub.rects[i]->w, sub.rects[i]->h, AV_PIX_FMT_RGBA,
                                                            SWS_POINT, NULL, NULL, NULL);
                if (!sub_convert_ctx) {
                    av_log(NULL, AV_LOG_FATAL, "Cannot initialize the sub conversion context\n");
                    return -1;
                }
                sws_scale(sub_convert_ctx,
                          sub.rects[i]->data, sub.rects[i]->linesize,
                          0, sub.rects[i]->h, data, linesize);

                av_freep(&sub.rects[i]->data[0]);
                av_freep(&sub.rects[i]->data[1]);
                av_freep(&sub.rects[i]->data[2]);
                av_freep(&sub.rects[i]->data[3]);
                sp->sub.rects[i]->data[0] = data[0];
                sp->sub.rects[i]->data[1] = data[1];
                sp->sub.rects[i]->data[2] = data[2];
                sp->sub.rects[i]->data[3] = data[3];
                sp->sub.rects[i]->linesize[0] = linesize[0];
                sp->sub.rects[i]->linesize[1] = linesize[1];
                sp->sub.rects[i]->linesize[2] = linesize[2];
                sp->sub.rects[i]->linesize[3] = linesize[3];
            }
        }
        is->subtitle.subpictq.put(sp);
    }
    sws_freeContext(sub_convert_ctx);
    av_log(NULL, AV_LOG_INFO, "subtitle thread end\n");
    return 0;
}

void Player::subtitle_display(VideoPicture *vp)
{
    struct stream_param *stream = (struct stream_param *)param;
    std::shared_ptr<SubtitlePicture> sp;
    if (subtitle.subpictq.peek(sp) == 0) {
        // skip to current present subtitle
        while (sp->serial < subtitle.subpictq_active_serial && subtitle.subpictq.get(sp) == 0)
            ;
        if (sp->serial < subtitle.subpictq_active_serial)
            goto dismiss;

        if(sp->sub.end_display_time == 0xffffffff || sp->sub.end_display_time == 0) {
            std::shared_ptr<SubtitlePicture> sp2;
            if(subtitle.subpictq.peek2(sp2) == 0) {
                if(vp->pts > sp2->pts) {
                    subtitle.subpictq.get(sp);
                }
            }
            else {
                if(vp->pts > sp->pts + 5) {
                    subtitle.subpictq.get(sp);
                }
            }
        }
        else {
            if (vp->pts > sp->pts + (double)sp->sub.end_display_time / 1000) {
                subtitle.subpictq.get(sp);
            }
        }

        bool show = vp->pts <= sp->pts + (double)sp->sub.end_display_time / 1000 &&
                    vp->pts >= sp->pts + (double)sp->sub.start_display_time / 1000;
        if(sp->sub.end_display_time == 0xffffffff || sp->sub.end_display_time == 0) {
            show = vp->pts >= sp->pts + (double)sp->sub.start_display_time / 1000;
        }

        if (show) {
            if (sp->sub.format == 0) {
                // Map the subtitle canvas (subw x subh) onto the displayed frame.
                // The canvas may differ from the frame, e.g. when the video is rotated
                // by its display matrix: keep the subtitle upright, scale it uniformly
                // to fit, center it horizontally, and keep it on the same (top / bottom) side.
                // When the canvas matches the frame, this is an identity mapping.
                const int W = vp->width;
                const int H = vp->height;
                const int cw = sp->subw > 0 ? sp->subw : W;
                const int ch = sp->subh > 0 ? sp->subh : H;
                const double scale = std::min((double)W / cw, (double)H / ch);
                for (int i = 0; i < sp->sub.num_rects; i++) {
                    int s_w = sp->sub.rects[i]->w;
                    int s_h = sp->sub.rects[i]->h;
                    int s_x = sp->sub.rects[i]->x;
                    int s_y = sp->sub.rects[i]->y;
                    if (s_w <= 0 || s_h <= 0) continue;
                    int d_w = std::max(1, (int)lround(s_w * scale));
                    int d_h = std::max(1, (int)lround(s_h * scale));
                    int d_x = (int)lround(W / 2.0 + (s_x - cw / 2.0) * scale);
                    int d_y;
                    if (s_y + s_h / 2.0 > ch / 2.0) {
                        // lower half: anchor the bottom edge
                        d_y = (int)lround((double)(s_y + s_h) * H / ch) - d_h;
                    }
                    else {
                        // upper half: anchor the top edge
                        d_y = (int)lround((double)s_y * H / ch);
                    }
                    for(int y = std::max(d_y, 0); y < H && y < d_y + d_h; y++){
                        int sy = (int)((int64_t)(y - d_y) * s_h / d_h);
                        if (sy >= s_h) break;
                        uint8_t *sublp = sp->sub.rects[i]->data[0];
                        uint8_t *displyp = vp->frame->data[0];
                        uint8_t *displup = vp->frame->data[1];
                        uint8_t *displvp = vp->frame->data[2];
                        sublp = sublp + sy * sp->sub.rects[i]->linesize[0];
                        displyp = displyp + y * vp->frame->linesize[0];
                        displup = displup + y / 2 * vp->frame->linesize[1];
                        displvp = displvp + y / 2 * vp->frame->linesize[2];
                        for(int x = std::max(d_x, 0); x < W && x < d_x + d_w; x++){
                            int sx = (int)((int64_t)(x - d_x) * s_w / d_w);
                            if (sx >= s_w) break;
                            uint8_t *subp = &sublp[sx * 4];
                            float a = subp[3] / 255.0f;
                            if (a == 0.0f) continue;
                            float r = subp[0] / 255.0f;
                            float g = subp[1] / 255.0f;
                            float b = subp[2] / 255.0f;
                            float dispy = displyp[x] / 255.0f;
                            float dispu = (displup[x/2] - 128.0f) / 255.0f;
                            float dispv = (displvp[x/2] - 128.0f) / 255.0f;
                            float r1 = 1.0f * dispy                  + 1.402f * dispv;
                            float g1 = 1.0f * dispy - 0.344f * dispu - 0.714f * dispv;
                            float b1 = 1.0f * dispy + 1.772f * dispu;
                            float r2 = r1*(1.0f-a) + r*a;
                            float g2 = g1*(1.0f-a) + g*a;
                            float b2 = b1*(1.0f-a) + b*a;
                            float Y =  0.299f * r2 + 0.587f * g2 + 0.114f * b2;
                            float U = -0.169f * r2 - 0.331f * g2 + 0.500f * b2;
                            float V =  0.500f * r2 - 0.419f * g2 - 0.081f * b2;
                            float final_Y = std::max(0.0f, std::min(Y * 255.0f, 255.0f));
                            float final_U = std::max(0.0f, std::min(U * 255.0f + 128.0f, 255.0f));
                            float final_V = std::max(0.0f, std::min(V * 255.0f + 128.0f, 255.0f));
                            displyp[x] = (uint8_t)final_Y;
                            displup[x/2] = (uint8_t)final_U;
                            displvp[x/2] = (uint8_t)final_V;
                        }
                    }
                }
            }
            else {
                bool ass = false;
                std::ostringstream os;
                for (int i = 0; i < sp->sub.num_rects; i++) {
                    if (sp->sub.rects[i]->text) {
                        os << sp->sub.rects[i]->text << std::endl;
                    }
                    if (sp->sub.rects[i]->ass) {
                        os << sp->sub.rects[i]->ass << std::endl;
                        ass = true;
                    }
                }
                stream->cc_draw(stream->stream, os.str().c_str(), ass?1:0);
                return;
            }
        }
    }
    dismiss:
    stream->cc_draw(stream->stream, NULL, 0);
}
