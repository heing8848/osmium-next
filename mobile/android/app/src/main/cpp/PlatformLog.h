#pragma once

#include <cstdio>

#if defined(OSMIUM_MOBILE_ANDROID)
#include <android/log.h>
#include <sys/resource.h>
#define OSMIUM_LOGI(tag, ...) __android_log_print(ANDROID_LOG_INFO, tag, __VA_ARGS__)
#define OSMIUM_LOGW(tag, ...) __android_log_print(ANDROID_LOG_WARN, tag, __VA_ARGS__)
#define OSMIUM_LOGE(tag, ...) __android_log_print(ANDROID_LOG_ERROR, tag, __VA_ARGS__)
#elif defined(OSMIUM_MOBILE_OHOS)
#include <hilog/log.h>
#include <sys/resource.h>
#ifndef OSMIUM_OHOS_LOG_DOMAIN
#define OSMIUM_OHOS_LOG_DOMAIN 0x4F53
#endif
#define OSMIUM_LOGI(tag, ...) OH_LOG_Print(LOG_APP, LOG_INFO, OSMIUM_OHOS_LOG_DOMAIN, tag, __VA_ARGS__)
#define OSMIUM_LOGW(tag, ...) OH_LOG_Print(LOG_APP, LOG_WARN, OSMIUM_OHOS_LOG_DOMAIN, tag, __VA_ARGS__)
#define OSMIUM_LOGE(tag, ...) OH_LOG_Print(LOG_APP, LOG_ERROR, OSMIUM_OHOS_LOG_DOMAIN, tag, __VA_ARGS__)
#elif defined(OSMIUM_MOBILE_APPLE) || defined(__APPLE__)
#include <pthread.h>
#include <sys/qos.h>
#define OSMIUM_LOGI(tag, ...) do { std::fprintf(stderr, "[I/%s] ", tag); std::fprintf(stderr, __VA_ARGS__); std::fprintf(stderr, "\n"); } while (0)
#define OSMIUM_LOGW(tag, ...) do { std::fprintf(stderr, "[W/%s] ", tag); std::fprintf(stderr, __VA_ARGS__); std::fprintf(stderr, "\n"); } while (0)
#define OSMIUM_LOGE(tag, ...) do { std::fprintf(stderr, "[E/%s] ", tag); std::fprintf(stderr, __VA_ARGS__); std::fprintf(stderr, "\n"); } while (0)
#else
#include <sys/resource.h>
#define OSMIUM_LOGI(tag, ...) do { std::fprintf(stderr, "[I/%s] ", tag); std::fprintf(stderr, __VA_ARGS__); std::fprintf(stderr, "\n"); } while (0)
#define OSMIUM_LOGW(tag, ...) do { std::fprintf(stderr, "[W/%s] ", tag); std::fprintf(stderr, __VA_ARGS__); std::fprintf(stderr, "\n"); } while (0)
#define OSMIUM_LOGE(tag, ...) do { std::fprintf(stderr, "[E/%s] ", tag); std::fprintf(stderr, __VA_ARGS__); std::fprintf(stderr, "\n"); } while (0)
#endif

namespace osmium::mobile
{
    inline void SetCurrentThreadRealtimePriority(int niceValue)
    {
#if defined(OSMIUM_MOBILE_APPLE) || defined(__APPLE__)
        const qos_class_t qos = (niceValue <= -6) ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED;
        pthread_set_qos_class_self_np(qos, 0);
#else
        setpriority(PRIO_PROCESS, 0, niceValue);
#endif
    }
}
