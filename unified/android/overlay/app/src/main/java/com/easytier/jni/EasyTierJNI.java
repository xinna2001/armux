package com.easytier.jni;

public final class EasyTierJNI {
    private static volatile boolean loaded = false;
    private static volatile Throwable loadError = null;

    static {
        try {
            System.loadLibrary("easytier_android_jni");
            loaded = true;
        } catch (Throwable t) {
            loadError = t;
        }
    }

    private EasyTierJNI() {}

    public static boolean isLoaded() {
        return loaded;
    }

    public static String getLoadErrorMessage() {
        return loadError == null ? null : loadError.toString();
    }

    public static native int setTunFd(String instanceName, int fd);

    public static native int parseConfig(String config);

    public static native int runNetworkInstance(String config);

    public static native int retainNetworkInstance(String[] instanceNames);

    public static native String collectNetworkInfos();

    public static native String getLastError();

    public static int stopAllInstances() {
        if (!loaded) {
            return -1;
        }
        return retainNetworkInstance(null);
    }
}
