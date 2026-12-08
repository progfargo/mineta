/* Android-specific calls: the static methods of MinetaActivity, over JNI
 * (android/app/src/main/java/app/mineta). */
#include <jni.h>
#include <stdbool.h>
#include <SDL3/SDL.h>
#include <SDL3/SDL_system.h>

/* FindClass cannot see app classes from SDL's thread; the class comes from the
 * activity object instead. */
static bool begin(JNIEnv ** env, jobject * activity, jclass * cls)
{
    *env = (JNIEnv *)SDL_GetAndroidJNIEnv();
    *activity = (jobject)SDL_GetAndroidActivity();
    if(*env == NULL || *activity == NULL) return false;
    *cls = (**env)->GetObjectClass(*env, *activity);
    return true;
}

static bool end(JNIEnv * env, jobject activity, jclass cls)
{
    bool failed = false;
    if((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        failed = true;
    }
    (*env)->DeleteLocalRef(env, cls);
    (*env)->DeleteLocalRef(env, activity);
    return !failed;
}

/* Opens a link with MinetaActivity.openUrl. False when it failed. */
bool mineta_android_open_url(const char * url)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return false;
    bool ok = false;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "openUrl", "(Ljava/lang/String;)Z");
    if(mid != NULL) {
        jstring s = (*env)->NewStringUTF(env, url);
        ok = (*env)->CallStaticBooleanMethod(env, cls, mid, s);
        (*env)->DeleteLocalRef(env, s);
    }
    return end(env, activity, cls) && ok;
}

/* Android's share sheet (MinetaActivity.shareText). */
void mineta_android_share(const char * title, const char * text)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "shareText", "(Ljava/lang/String;Ljava/lang/String;)Z");
    if(mid != NULL) {
        jstring s_title = (*env)->NewStringUTF(env, title);
        jstring s_text = (*env)->NewStringUTF(env, text);
        (*env)->CallStaticBooleanMethod(env, cls, mid, s_title, s_text);
        (*env)->DeleteLocalRef(env, s_title);
        (*env)->DeleteLocalRef(env, s_text);
    }
    end(env, activity, cls);
}

/* Starts watching the position (MinetaActivity.watchStart). */
void mineta_android_watch_start(void)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "watchStart", "()V");
    if(mid != NULL) (*env)->CallStaticVoidMethod(env, cls, mid);
    end(env, activity, cls);
}

/* The watch: 0 off, 1 waiting, 2 a fix (lat and lng filled), 3 refused. */
int mineta_android_watch_state(double * lat, double * lng)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return 0;
    int state = 0;
    jmethodID m_state = (*env)->GetStaticMethodID(env, cls, "watchState", "()I");
    jmethodID m_lat = (*env)->GetStaticMethodID(env, cls, "watchLat", "()D");
    jmethodID m_lng = (*env)->GetStaticMethodID(env, cls, "watchLng", "()D");
    if(m_state != NULL && m_lat != NULL && m_lng != NULL) {
        state = (*env)->CallStaticIntMethod(env, cls, m_state);
        *lat = (*env)->CallStaticDoubleMethod(env, cls, m_lat);
        *lng = (*env)->CallStaticDoubleMethod(env, cls, m_lng);
    }
    if(!end(env, activity, cls)) state = 0;
    return state;
}

/* Starts an HTTPS request (MinetaActivity.httpStart); body_path "" is a GET. */
void mineta_android_http_start(int slot, const char * url, const char * user_agent, const char * path, const char * body_path, int timeout_ms)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "httpStart",
        "(ILjava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;I)V");
    if(mid != NULL) {
        jstring s_url = (*env)->NewStringUTF(env, url);
        jstring s_agent = (*env)->NewStringUTF(env, user_agent);
        jstring s_path = (*env)->NewStringUTF(env, path);
        jstring s_body = (*env)->NewStringUTF(env, body_path);
        (*env)->CallStaticVoidMethod(env, cls, mid, slot, s_url, s_agent, s_path, s_body, timeout_ms);
        (*env)->DeleteLocalRef(env, s_url);
        (*env)->DeleteLocalRef(env, s_agent);
        (*env)->DeleteLocalRef(env, s_path);
        (*env)->DeleteLocalRef(env, s_body);
    }
    end(env, activity, cls);
}

/* The request: 0 empty, 1 running, 2 done (status filled), 3 failed. */
int mineta_android_http_state(int slot, int * status)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return 3;
    int state = 3;
    jmethodID m_state = (*env)->GetStaticMethodID(env, cls, "httpState", "(I)I");
    jmethodID m_status = (*env)->GetStaticMethodID(env, cls, "httpStatus", "(I)I");
    if(m_state != NULL && m_status != NULL) {
        state = (*env)->CallStaticIntMethod(env, cls, m_state, slot);
        *status = (*env)->CallStaticIntMethod(env, cls, m_status, slot);
    }
    if(!end(env, activity, cls)) state = 3;
    return state;
}

/* Empties the slot (MinetaActivity.httpClear). */
void mineta_android_http_clear(int slot)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "httpClear", "(I)V");
    if(mid != NULL) (*env)->CallStaticVoidMethod(env, cls, mid, slot);
    end(env, activity, cls);
}

/* Saves the file at path where the driver picks (MinetaActivity.fileSave). */
void mineta_android_file_save(const char * path, const char * name)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "fileSave", "(Ljava/lang/String;Ljava/lang/String;)V");
    if(mid != NULL) {
        jstring s_path = (*env)->NewStringUTF(env, path);
        jstring s_name = (*env)->NewStringUTF(env, name);
        (*env)->CallStaticVoidMethod(env, cls, mid, s_path, s_name);
        (*env)->DeleteLocalRef(env, s_path);
        (*env)->DeleteLocalRef(env, s_name);
    }
    end(env, activity, cls);
}

/* Copies a file the driver picks to path (MinetaActivity.fileOpen). */
void mineta_android_file_open(const char * path)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "fileOpen", "(Ljava/lang/String;)V");
    if(mid != NULL) {
        jstring s_path = (*env)->NewStringUTF(env, path);
        (*env)->CallStaticVoidMethod(env, cls, mid, s_path);
        (*env)->DeleteLocalRef(env, s_path);
    }
    end(env, activity, cls);
}

/* The copy: 0 idle, 1 running, 2 done, 3 failed, 4 cancelled. */
int mineta_android_file_state(void)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return 3;
    int state = 3;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "fileState", "()I");
    if(mid != NULL) state = (*env)->CallStaticIntMethod(env, cls, mid);
    if(!end(env, activity, cls)) state = 3;
    return state;
}

void mineta_android_file_clear(void)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "fileClear", "()V");
    if(mid != NULL) (*env)->CallStaticVoidMethod(env, cls, mid);
    end(env, activity, cls);
}

/* Starts the app afresh (MinetaActivity.restartApp). */
void mineta_android_restart(void)
{
    JNIEnv * env; jobject activity; jclass cls;
    if(!begin(&env, &activity, &cls)) return;
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "restartApp", "()V");
    if(mid != NULL) (*env)->CallStaticVoidMethod(env, cls, mid);
    end(env, activity, cls);
}
