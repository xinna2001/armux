use dashmap::DashMap;
use easytier::{
    common::config::{ConfigFileControl, ConfigLoader as _, TomlConfigLoader},
    instance_manager::NetworkInstanceManager,
};
use jni::JNIEnv;
use jni::objects::{JClass, JObjectArray, JString};
use jni::sys::{jint, jstring};
use once_cell::sync::Lazy;
use std::collections::HashMap;
use std::ptr;
use std::sync::Mutex;

static LOGGER_INIT: Lazy<()> = Lazy::new(|| {
    android_logger::init_once(
        android_logger::Config::default()
            .with_max_level(log::LevelFilter::Info)
            .with_tag("PocketHUD-EasyTier"),
    );
});

static INSTANCE_NAME_ID_MAP: Lazy<DashMap<String, uuid::Uuid>> = Lazy::new(DashMap::new);
static INSTANCE_MANAGER: Lazy<NetworkInstanceManager> = Lazy::new(NetworkInstanceManager::new);
static LAST_ERROR: Lazy<Mutex<Option<String>>> = Lazy::new(|| Mutex::new(None));

fn set_error_msg(msg: impl Into<String>) {
    let s = msg.into();
    log::error!("{}", s);
    if let Ok(mut guard) = LAST_ERROR.lock() {
        *guard = Some(s);
    }
}

fn clear_error_msg() {
    if let Ok(mut guard) = LAST_ERROR.lock() {
        *guard = None;
    }
}

fn get_last_error_str() -> Option<String> {
    LAST_ERROR.lock().ok().and_then(|g| g.clone())
}

fn jstring_to_rust(env: &mut JNIEnv, jstr: &JString) -> Result<String, String> {
    let java_str = env
        .get_string(jstr)
        .map_err(|e| format!("Failed to read Java string: {:?}", e))?;
    java_str
        .to_str()
        .map(|s| s.to_owned())
        .map_err(|_| "Invalid UTF-8 in Java string".to_string())
}

fn throw_runtime_exception(env: &mut JNIEnv, msg: &str) {
    let _ = env.throw_new("java/lang/RuntimeException", msg);
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_easytier_jni_EasyTierJNI_setTunFd(
    mut env: JNIEnv,
    _class: JClass,
    inst_name: JString,
    fd: jint,
) -> jint {
    Lazy::force(&LOGGER_INIT);
    clear_error_msg();

    let name = match jstring_to_rust(&mut env, &inst_name) {
        Ok(s) => s,
        Err(e) => {
            set_error_msg(&e);
            throw_runtime_exception(&mut env, &e);
            return -1;
        }
    };

    let Some(entry) = INSTANCE_NAME_ID_MAP.get(&name) else {
        let err = format!("EasyTier instance '{}' not found", name);
        set_error_msg(&err);
        return -1;
    };
    let inst_id = *entry.value();
    drop(entry);

    match INSTANCE_MANAGER.set_tun_fd(&inst_id, fd) {
        Ok(_) => {
            log::info!("Bound Android VpnService TUN fd={} to '{}'", fd, name);
            0
        }
        Err(e) => {
            let err = format!("set_tun_fd failed for '{}': {:?}", name, e);
            set_error_msg(&err);
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_easytier_jni_EasyTierJNI_parseConfig(
    mut env: JNIEnv,
    _class: JClass,
    config: JString,
) -> jint {
    Lazy::force(&LOGGER_INIT);
    clear_error_msg();

    let cfg_str = match jstring_to_rust(&mut env, &config) {
        Ok(s) => s,
        Err(e) => {
            set_error_msg(&e);
            throw_runtime_exception(&mut env, &e);
            return -1;
        }
    };

    match TomlConfigLoader::new_from_str(&cfg_str) {
        Ok(_) => 0,
        Err(e) => {
            let err = format!("Failed to parse EasyTier TOML config: {:?}", e);
            set_error_msg(&err);
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_easytier_jni_EasyTierJNI_runNetworkInstance(
    mut env: JNIEnv,
    _class: JClass,
    config: JString,
) -> jint {
    Lazy::force(&LOGGER_INIT);
    clear_error_msg();

    let cfg_str = match jstring_to_rust(&mut env, &config) {
        Ok(s) => s,
        Err(e) => {
            set_error_msg(&e);
            throw_runtime_exception(&mut env, &e);
            return -1;
        }
    };

    let cfg = match TomlConfigLoader::new_from_str(&cfg_str) {
        Ok(c) => c,
        Err(e) => {
            let err = format!("Failed to parse EasyTier TOML config: {:?}", e);
            set_error_msg(&err);
            return -1;
        }
    };

    let inst_name = cfg.get_inst_name();
    if INSTANCE_NAME_ID_MAP.contains_key(&inst_name) {
        // Stop stale instance with the same name before re-creating
        let keep_ids: Vec<uuid::Uuid> = INSTANCE_NAME_ID_MAP
            .iter()
            .filter(|kv| kv.key() != &inst_name)
            .map(|kv| *kv.value())
            .collect();
        let _ = INSTANCE_MANAGER.retain_network_instance(keep_ids);
        INSTANCE_NAME_ID_MAP.remove(&inst_name);
    }

    match INSTANCE_MANAGER.run_network_instance(cfg, false, ConfigFileControl::STATIC_CONFIG) {
        Ok(id) => {
            log::info!("Started EasyTier network instance '{}' (id={})", inst_name, id);
            INSTANCE_NAME_ID_MAP.insert(inst_name, id);
            0
        }
        Err(e) => {
            let err = format!("Failed to start EasyTier instance: {:?}", e);
            set_error_msg(&err);
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_easytier_jni_EasyTierJNI_retainNetworkInstance(
    mut env: JNIEnv,
    _class: JClass,
    instance_names: JObjectArray,
) -> jint {
    Lazy::force(&LOGGER_INIT);
    clear_error_msg();

    if instance_names.is_null() {
        if let Err(e) = INSTANCE_MANAGER.retain_network_instance(Vec::new()) {
            set_error_msg(format!("retain_network_instance(empty) failed: {:?}", e));
            return -1;
        }
        INSTANCE_NAME_ID_MAP.clear();
        return 0;
    }

    let len = match env.get_array_length(&instance_names) {
        Ok(n) => n as usize,
        Err(e) => {
            set_error_msg(format!("get_array_length failed: {:?}", e));
            return -1;
        }
    };

    if len == 0 {
        if let Err(e) = INSTANCE_MANAGER.retain_network_instance(Vec::new()) {
            set_error_msg(format!("retain_network_instance(empty) failed: {:?}", e));
            return -1;
        }
        INSTANCE_NAME_ID_MAP.clear();
        return 0;
    }

    let mut names = Vec::with_capacity(len);
    for i in 0..len {
        if let Ok(obj) = env.get_object_array_element(&instance_names, i as i32) {
            if !obj.is_null() {
                let jstr = JString::from(obj);
                if let Ok(s) = jstring_to_rust(&mut env, &jstr) {
                    names.push(s);
                }
            }
        }
    }

    let keep_ids: Vec<uuid::Uuid> = names
        .iter()
        .filter_map(|n| INSTANCE_NAME_ID_MAP.get(n).map(|id| *id))
        .collect();

    if let Err(e) = INSTANCE_MANAGER.retain_network_instance(keep_ids) {
        set_error_msg(format!("retain_network_instance failed: {:?}", e));
        return -1;
    }
    INSTANCE_NAME_ID_MAP.retain(|k, _| names.contains(k));
    0
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_easytier_jni_EasyTierJNI_collectNetworkInfos(
    env: JNIEnv,
    _class: JClass,
) -> jstring {
    Lazy::force(&LOGGER_INIT);

    let collected = match INSTANCE_MANAGER.collect_network_infos_sync() {
        Ok(infos) => infos,
        Err(e) => {
            set_error_msg(format!("collect_network_infos_sync failed: {:?}", e));
            return ptr::null_mut();
        }
    };

    let mut out_map = HashMap::new();
    for (inst_id, info) in collected {
        if let Some(name) = INSTANCE_MANAGER.get_instance_name(&inst_id) {
            out_map.insert(name, info);
        }
    }

    let json_str = serde_json::to_string(&out_map).unwrap_or_else(|_| "{}".to_string());
    match env.new_string(&json_str) {
        Ok(s) => s.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_easytier_jni_EasyTierJNI_getLastError(
    env: JNIEnv,
    _class: JClass,
) -> jstring {
    match get_last_error_str() {
        Some(err) => match env.new_string(&err) {
            Ok(s) => s.into_raw(),
            Err(_) => ptr::null_mut(),
        },
        None => ptr::null_mut(),
    }
}
