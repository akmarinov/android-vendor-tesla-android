/*
 * Copyright (C) 2020 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include <string>
#include <log/log.h>
#include <cutils/properties.h>
#include <stdint.h>
#include <inttypes.h>
#include <stdlib.h>
#include <cmath>
#include <time.h>

#include "gnss.h"
#include "gnss_configuration.h"
#include "gnss_measurement.h"
#include "agnss.h"

namespace {
constexpr char kGnssDeviceName[] = "Tesla Android GPS";

using goldfish::ahg10::GnssLocation;
/* GnssLocationFlags is not using-declared: HIDL generates it as a namespace, and a
 * using-declaration cannot name one, so the flags are referred to qualified. */

/*
 * Last fix persisted by tesla-android-virtual-gnss, surviving a reboot. One property holding
 * "latitude,longitude,horizontal_accuracy_meters,timestamp_ms" rather than four: each persist
 * write costs an SD card rewrite, and a single property can never be read half-updated.
 */
constexpr char kLastFixProperty[] = "persist.vendor.tesla-android.gps.last.fix";

/* Guards against stale or nonsensical persisted values. */
constexpr double kMaxSanityLatitude = 90.0;
constexpr double kMaxSanityLongitude = 180.0;
constexpr double kMaxSanityAccuracyMeters = 100000.0;
constexpr int64_t kMinSanityTimestampMs = 1000000000000;  // 2001-09-09
constexpr int64_t kMaxSanityTimestampMs = 4102444800000;  // 2100-01-01
/* Older than this and the position is not worth claiming (wall clock, so a clock that is
 * still unsynced after boot passes the check instead of hiding the fix). */
constexpr int64_t kMaxLastKnownAgeMs = 7LL * 24 * 60 * 60 * 1000;
/* Persisted properties are loaded long before the HAL starts; a few retries only cover a race. */
constexpr int kLastKnownMaxAttempts = 5;

/** Reads one comma-separated number, leaving the cursor on the separator. */
bool parseField(char **cursor, double *out, double lowerBound, double upperBound) {
    char *end = nullptr;
    double parsed = strtod(*cursor, &end);

    if (end == *cursor || !std::isfinite(parsed) || parsed < lowerBound || parsed > upperBound) {
        return false;
    }
    *out = parsed;
    *cursor = end;
    return true;
}

int64_t wallClockMs(void) {
    struct timespec now;

    if (clock_gettime(CLOCK_REALTIME, &now) != 0) {
        return 0;
    }
    return static_cast<int64_t>(now.tv_sec) * 1000 + now.tv_nsec / 1000000;
}

/**
 * Reads the persisted last-known fix. Latitude, longitude, accuracy and timestamp are all
 * required: the framework drops locations without an accuracy or a time (Location.isComplete()),
 * and without a timestamp a stale position could not be aged out at all.
 */
bool readLastKnownFix(GnssLocation *location) {
    char value[PROP_VALUE_MAX] = {0};
    char *cursor = value;
    char *end = nullptr;
    double latitudeDegrees = 0.0;
    double longitudeDegrees = 0.0;
    double accuracyMeters = 0.0;
    long long timestampMs = 0;

    if (property_get(kLastFixProperty, value, "") <= 0) {
        return false;
    }
    if (!parseField(&cursor, &latitudeDegrees, -kMaxSanityLatitude, kMaxSanityLatitude) ||
        *cursor++ != ',' ||
        !parseField(&cursor, &longitudeDegrees, -kMaxSanityLongitude, kMaxSanityLongitude) ||
        *cursor++ != ',' ||
        !parseField(&cursor, &accuracyMeters, 0.0, kMaxSanityAccuracyMeters) ||
        *cursor++ != ',') {
        return false;
    }
    timestampMs = strtoll(cursor, &end, 10);
    if (end == cursor || *end != '\0' || timestampMs < static_cast<long long>(kMinSanityTimestampMs) ||
        timestampMs > static_cast<long long>(kMaxSanityTimestampMs)) {
        return false;
    }

    /* A clock that has not been synced since boot reads older than the fix: not the fix's fault. */
    int64_t nowMs = wallClockMs();
    if (nowMs > static_cast<int64_t>(timestampMs) &&
        nowMs - static_cast<int64_t>(timestampMs) > kMaxLastKnownAgeMs) {
        return false;
    }

    // No altitude, speed or bearing, and the timestamp stays the one from the fix itself: a
    // last-known position must not be dressed up as a live fix.
    *location = {
        .gnssLocationFlags = static_cast<unsigned short>(
            goldfish::ahg10::GnssLocationFlags::HAS_LAT_LONG |
            goldfish::ahg10::GnssLocationFlags::HAS_HORIZONTAL_ACCURACY),
        .latitudeDegrees = latitudeDegrees,
        .longitudeDegrees = longitudeDegrees,
        .altitudeMeters = 0.0,
        .speedMetersPerSec = 0.0,
        .bearingDegrees = 0.0,
        .horizontalAccuracyMeters = static_cast<float>(accuracyMeters),
        .verticalAccuracyMeters = 0.0,
        .speedAccuracyMetersPerSecond = 0.0,
        .bearingAccuracyDegrees = 0.0,
        .timestamp = static_cast<int64_t>(timestampMs),
    };
    return true;
}
};

namespace goldfish {

sp<ahg20::IGnssCallback> goldfish::Gnss20::sGnssCallback = nullptr;

Return<sp<ahg20::IGnssConfiguration>> Gnss20::getExtensionGnssConfiguration_2_0() {
    return new GnssConfiguration20();
}

Return<sp<ahg20::IGnssDebug>> Gnss20::getExtensionGnssDebug_2_0() {
    return nullptr;
}

Return<sp<ahg20::IAGnss>> Gnss20::getExtensionAGnss_2_0() {
    return new AGnss20();
}

Return<sp<ahg20::IAGnssRil>> Gnss20::getExtensionAGnssRil_2_0() {
    return nullptr;
}

Return<sp<ahg20::IGnssMeasurement>> Gnss20::getExtensionGnssMeasurement_2_0() {
    return new GnssMeasurement20();
}

Return<bool> Gnss20::setCallback_2_0(const sp<ahg20::IGnssCallback>& callback) {
    if (callback == nullptr) {
        return false;
    } else {
        using Caps = ahg20::IGnssCallback::Capabilities;
        callback->gnssSetCapabilitiesCb_2_0(Caps::MEASUREMENTS | 0);
        callback->gnssNameCb(kGnssDeviceName);
        callback->gnssSetSystemInfoCb({.yearOfHw = 2023});
        sGnssCallback = callback;
        return true;
    }
}

Return<sp<ahgmc10::IMeasurementCorrections>> Gnss20::getExtensionMeasurementCorrections() {
    return nullptr;
}

Return<sp<ahgvc10::IGnssVisibilityControl>> Gnss20::getExtensionVisibilityControl() {
    return nullptr;
}

Return<sp<ahg20::IGnssBatching>> Gnss20::getExtensionGnssBatching_2_0() {
    return nullptr;
}

Return<bool> Gnss20::injectBestLocation_2_0(const ahg20::GnssLocation& location) {
    (void)location;
    return true;
}

Return<bool> Gnss20::setPositionMode_1_1(ahg10::IGnss::GnssPositionMode mode,
                                         ahg10::IGnss::GnssPositionRecurrence recurrence,
                                         uint32_t minIntervalMs, uint32_t preferredAccuracyMeters,
                                         uint32_t preferredTimeMs, bool lowPowerMode) {
    (void)mode;
    (void)recurrence;
    (void)minIntervalMs;
    (void)preferredAccuracyMeters;
    (void)preferredTimeMs;
    (void)lowPowerMode;
    return true;
}

Return<bool> Gnss20::start() {
    if (mIsActive) {
        ALOGW("Gnss has started. Restarting...");
        stop();
    }

    mIsActive = true;
    mThread = std::thread([this]() {
        bool lastKnownHandled = false;
        int lastKnownAttempts = 0;
        while (mIsActive) {
            unsigned short flags =
                 ahg10::GnssLocationFlags::HAS_LAT_LONG |
                 ahg10::GnssLocationFlags::HAS_VERTICAL_ACCURACY |
                 ahg10::GnssLocationFlags::HAS_HORIZONTAL_ACCURACY;

            char latitudeDegreesString[PROP_VALUE_MAX] = {0};
            char longitudeDegreesString[PROP_VALUE_MAX] = {0};
            char verticalAccuracyMetersString[PROP_VALUE_MAX] = {0};
            char timestampString[PROP_VALUE_MAX] = {0};
            char speedString[PROP_VALUE_MAX] = {0};
            char bearingString[PROP_VALUE_MAX] = {0};

            bool haveLiveFix =
                property_get("vendor.tesla-android.gps.latitude", latitudeDegreesString, "") > 0
                && property_get("vendor.tesla-android.gps.longitude", longitudeDegreesString, "") > 0
                && property_get("vendor.tesla-android.gps.vertical_accuracy", verticalAccuracyMetersString, "") > 0
                && property_get("vendor.tesla-android.gps.timestamp", timestampString, "") > 0;

            if (haveLiveFix) {
                double speedMetersPerSec = 0.0;
                if (property_get("vendor.tesla-android.gps.speed", speedString, "") > 0
                    && std::string(speedString) != "not-available" && std::isdigit(speedString[0])) {
                    speedMetersPerSec = atof(speedString);
                    flags |= ahg10::GnssLocationFlags::HAS_SPEED;
                }

                double bearingDegrees = 0.0;
                if (property_get("vendor.tesla-android.gps.bearing", bearingString, "") > 0
                    && std::string(bearingString) != "not-available" && std::isdigit(bearingString[0])) {
                    bearingDegrees = atof(bearingString);
                    flags |= ahg10::GnssLocationFlags::HAS_BEARING;
                }

                ahg10::GnssLocation location = {
                     .gnssLocationFlags = flags,
                     .latitudeDegrees = atof(latitudeDegreesString),
                     .longitudeDegrees = atof(longitudeDegreesString),
                     .altitudeMeters = 0.0,
                     .speedMetersPerSec = static_cast<float>(speedMetersPerSec),
                     .bearingDegrees = static_cast<float>(bearingDegrees),
                     .horizontalAccuracyMeters = static_cast<float>(atof(verticalAccuracyMetersString)),
                     .verticalAccuracyMeters = 0.0,
                     .speedAccuracyMetersPerSecond = 0.0,
                     .bearingAccuracyDegrees = 0.0,
                     .timestamp = atoll(timestampString),
                };

                this->reportLocation(location);
            } else if (!lastKnownHandled && sGnssCallback != nullptr &&
                       ++lastKnownAttempts <= kLastKnownMaxAttempts) {
                /*
                 * Nothing live yet: the browser has not sent a fix since boot. Report the snapshot
                 * left by the previous boot once so getLastLocation() has a plausible position;
                 * repeating it every second would make a stale fix look like a live stream. The
                 * retries are bounded because the property stays absent on a device that never had
                 * a fix, and they cover the persist properties not being loaded yet when the HAL
                 * starts. Waiting for the callback keeps the report from being thrown away.
                 */
                ahg10::GnssLocation lastKnown;
                bool haveLastKnown = readLastKnownFix(&lastKnown);

                lastKnownHandled = haveLastKnown || lastKnownAttempts >= kLastKnownMaxAttempts;
                if (haveLastKnown) {
                    ALOGI("No live fix, reporting last-known position %f,%f from %" PRId64,
                          lastKnown.latitudeDegrees, lastKnown.longitudeDegrees,
                          lastKnown.timestamp);
                    this->reportLocation(lastKnown);
                }
            }

            std::this_thread::sleep_for(std::chrono::milliseconds(1000));
        }
    });

    return true;
}

Return<bool> Gnss20::stop() {
    mIsActive = false;
    if (mThread.joinable()) {
        mThread.join();
    }
    return true;
}

Return<void> Gnss20::cleanup() {
    return {};
}

Return<bool> Gnss20::injectTime(int64_t timeMs, int64_t timeReferenceMs,
                                int32_t uncertaintyMs) {
    (void)timeMs;
    (void)timeReferenceMs;
    (void)uncertaintyMs;
    return true;
}

Return<bool> Gnss20::injectLocation(double latitudeDegrees, double longitudeDegrees,
                                    float accuracyMeters) {
    (void)latitudeDegrees;
    (void)longitudeDegrees;
    (void)accuracyMeters;
    return false;
}

Return<void> Gnss20::deleteAidingData(ahg10::IGnss::GnssAidingData aidingDataFlags) {
    (void)aidingDataFlags;
    return {};
}

Return<sp<ahg10::IGnssGeofencing>> Gnss20::getExtensionGnssGeofencing() {
    return nullptr;
}

Return<sp<ahg10::IGnssNavigationMessage>> Gnss20::getExtensionGnssNavigationMessage() {
    return nullptr;
}

Return<sp<ahg10::IGnssXtra>> Gnss20::getExtensionXtra() {
    return nullptr;
}

//// deprecated and old versions ///////////////////////////////////////////////
Return<bool> Gnss20::setCallback_1_1(const sp<ahg11::IGnssCallback>&) {
    return false;
}

Return<sp<ahg11::IGnssMeasurement>> Gnss20::getExtensionGnssMeasurement_1_1() {
    return nullptr;
}

Return<sp<ahg11::IGnssConfiguration>> Gnss20::getExtensionGnssConfiguration_1_1() {
    return nullptr;
}

Return<bool> Gnss20::setCallback(const sp<ahg10::IGnssCallback>&) {
    return false;
}

Return<sp<ahg10::IGnssMeasurement>> Gnss20::getExtensionGnssMeasurement() {
    return nullptr;
}

Return<sp<ahg10::IAGnss>> Gnss20::getExtensionAGnss() {
    return nullptr;
}

Return<sp<ahg10::IGnssNi>> Gnss20::getExtensionGnssNi() {
    return nullptr;
}

Return<sp<ahg10::IGnssDebug>> Gnss20::getExtensionGnssDebug() {
    return nullptr;
}

Return<sp<ahg10::IGnssBatching>> Gnss20::getExtensionGnssBatching() {
    return nullptr;
}

Return<bool> Gnss20::injectBestLocation(const ahg10::GnssLocation&) {
    return false;
}

Return<bool> Gnss20::setPositionMode(ahg10::IGnss::GnssPositionMode,
                                     ahg10::IGnss::GnssPositionRecurrence,
                                     uint32_t, uint32_t, uint32_t) {
    return false;
}

Return<sp<ahg10::IGnssConfiguration>> Gnss20::getExtensionGnssConfiguration() {
    return nullptr;
}

Return<sp<ahg10::IAGnssRil>> Gnss20::getExtensionAGnssRil() {
    return nullptr;
}

Return<void> Gnss20::reportLocation(const ahg10::GnssLocation& location) const {
    std::unique_lock<std::mutex> lock(mMutex);
    if (sGnssCallback == nullptr) {
        ALOGE("%s: sGnssCallback is null.", __func__);
        return {};
    }
    sGnssCallback->gnssLocationCb(location);
    return {};
}

}  // namespace goldfish
