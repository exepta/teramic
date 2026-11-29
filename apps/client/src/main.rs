mod alchemy_smoke;
mod appearance_smoke;
mod audio_preferences;
mod avatar_smoke;
mod biome_smoke;
mod bootstrap;
mod botanical_smoke;
mod breeding_smoke;
mod building_local_smoke;
mod building_smoke;
mod camera_smoke;
mod cave_showcase;
mod cave_structures_smoke;
mod character_live;
mod chat_smoke;
mod claims_smoke;
mod construction_mode_smoke;
mod crafting_smoke;
mod creature_audio;
mod creature_smoke;
mod crusher_audio;
mod crusher_smoke;
mod custom_smoke;
mod daylight_smoke;
mod debug_logging;
mod diagnostic_report;
mod drop_smoke;
mod ecology_smoke;
mod equipment_smoke;
mod farming_smoke;
mod fiverr_grass_smoke;
mod flower_wither_smoke;
mod fluid_smoke;
mod fluid_source_smoke;
mod foliage_smoke;
mod food_smoke;
mod footsteps;
mod furnace_smoke;
mod geology_smoke;
mod hand_smoke;
mod hud_smoke;
mod hydraulics_smoke;
mod hydrology_smoke;
mod inventory_benchmark;
mod inventory_smoke;
mod kinetic_smoke;
mod kingdom_smoke;
mod kingdom_starters_smoke;
mod kingdom_ui_smoke;
mod lantern_smoke;
mod loading_smoke;
mod localization_smoke;
mod main_diagnostics;
mod materials_smoke;
mod memory_hints;
mod menu_smoke;
mod minimap_smoke;
mod mixer_smoke;
mod mob_health_smoke;
mod network_smoke;
mod npc_work_smoke;
mod ore_smoke;
mod package_verify;
mod performance_edits;
mod performance_route;
mod performance_soak;
mod pet_commands_smoke;
mod physics_smoke;
mod reef_smoke;
mod rgb_logistics_smoke;
mod riding_smoke;
mod runtime_health;
mod saved_construction_smoke;
mod season_smoke;
mod sessions;
mod settings_smoke;
mod smoke_test;
mod spider_smoke;
mod stalker_smoke;
mod status_effect_smoke;
mod surface_smoke;
mod survival_smoke;
mod systems_smoke;
mod taming_smoke;
mod task_pools;
mod track_smoke;
mod tree_collapse_smoke;
mod ui_audio;
mod village_smoke;
mod water_audio;
mod water_contacts;
mod waterfall_smoke;
mod web_constructions_smoke;
mod window_gallery_smoke;
// Chunk workers create and release large temporary vertex streams while the
// render thread publishes the preceding sections.
#[cfg(all(target_os = "linux", target_env = "gnu"))]
#[global_allocator]
static ALLOCATOR: tikv_jemallocator::Jemalloc = tikv_jemallocator::Jemalloc;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    if std::env::args().any(|argument| argument == "--help") {
        println!(
            "terra-client [--verify-package --connect IP:PORT] [--connect IP:PORT] [--profile NAME] [--gender=f|m]\nDefault: TERAMIC main menu. Persistent local identity: configs/profile.toml.\n--profile NAME selects configs/profiles/NAME.toml with its own persistent UUID for local multi-client testing.\n--gender=f or --gender=m selects and remembers the female or male avatar for that profile.\nAlternatively override the identity file with TERRA_PROFILE_FILE. Duplicate UUID protection remains enabled."
        );
        return Ok(());
    }
    if std::env::args().any(|argument| argument == "--verify-package") {
        return package_verify::run();
    }
    let mut app = bootstrap::build_app()?;
    let debug_log = app
        .world()
        .get_resource::<debug_logging::DebugLog>()
        .cloned();
    let exit = app.run();
    if let Some(debug_log) = debug_log {
        match debug_log.finish(&exit) {
            Ok(Some(path)) => tracing::info!(path = %path.display(), "Saved debug report"),
            Ok(None) => {}
            Err(error) => tracing::warn!(%error, "Could not save debug report"),
        }
    }
    if exit.is_error() {
        return Err("Client exited with an error".into());
    }
    Ok(())
}

mod train_audio;
