import bevy_pbr::render::pbr_functions::alpha_discard;
import bevy_pbr::render::pbr_fragment::pbr_input_from_standard_material;
import bevy_pbr::decal::clustered::apply_decals;
@if(PREPASS_PIPELINE)
import bevy_pbr::prepass::io::VertexOutput;
@if(PREPASS_PIPELINE)
import bevy_pbr::prepass::io::FragmentOutput;
@if(PREPASS_PIPELINE)
import bevy_pbr::deferred::functions::deferred_output;
@if(!(PREPASS_PIPELINE))
import bevy_pbr::render::forward_io::VertexOutput;
@if(!(PREPASS_PIPELINE))
import bevy_pbr::render::forward_io::FragmentOutput;
@if(!(PREPASS_PIPELINE))
import bevy_pbr::render::pbr_functions::apply_pbr_lighting;
@if(!(PREPASS_PIPELINE))
import bevy_pbr::render::pbr_functions::main_pass_post_lighting_processing;
@if(!(PREPASS_PIPELINE))
import bevy_pbr::render::pbr_types::STANDARD_MATERIAL_FLAGS_UNLIT_BIT;
import bevy_pbr::render::mesh_view_bindings::globals;
import bevy_pbr::render::pbr_bindings;
import bevy_pbr::render::mesh_bindings::mesh;
@if(VISIBILITY_RANGE_DITHER)
import bevy_pbr::render::pbr_functions::visibility_range_dither;

@if(BINDLESS)
enable wgpu_binding_array;

struct TerraWeather {
    wind: vec4<f32>,
    surface: vec4<f32>,
    tint: vec4<f32>,
    leaves: vec4<f32>,
    grass: vec4<f32>,
    vegetation: vec4<f32>,
    flowers: array<vec4<f32>, 64>,
    footprints: array<vec4<f32>, 1024>,
    liquid: vec4<f32>,
    particle: vec4<f32>,
};
@if(BINDLESS) {
struct WetMaterialIndices {
    weather: u32,
    detail: u32,
};
struct WetParameters {
    detail: vec4<f32>,
};
struct WetWeatherInputs {
    surface: vec4<f32>,
    tint: vec4<f32>,
    grass: vec4<f32>,
    vegetation: vec4<f32>,
};
@group(constants::MATERIAL_BIND_GROUP) @binding(100) var<storage, read> wet_indices: array<WetMaterialIndices>;
@group(constants::MATERIAL_BIND_GROUP) @binding(101) var<storage, read> wet_weather: binding_array<TerraWeather>;
@group(constants::MATERIAL_BIND_GROUP) @binding(102) var<storage, read> wet_parameters: array<WetParameters>;
} @else {
@group(constants::MATERIAL_BIND_GROUP) @binding(101) var<storage, read> terra_weather: TerraWeather;
// The non-bindless fallback retains the original shared parameter bindings.
@group(constants::MATERIAL_BIND_GROUP) @binding(102) var<uniform> terra_detail: vec4<f32>;
}

fn terrain_opacity(input: VertexOutput) -> f32 {
@if(BINDLESS) {
    let slot = mesh[input.instance_index].material_and_lightmap_bind_group_slot & 0xffffu;
    return pbr_bindings::material_array[pbr_bindings::material_indices[slot].material].base_color.a;
} @else {
    return pbr_bindings::material.base_color.a;
}
}

fn imprint_cutout(p: vec3<f32>, slot: u32) -> bool {
    let cell = vec2<i32>(floor(p.xz * 2.0));
    let bucket = ((bitcast<u32>(cell.x) * 0x8da6b343u) ^ (bitcast<u32>(cell.y) * 0xd8163841u)) % 128u;
    for (var i = 0u; i < 4u; i += 1u) {
        let index = bucket * 8u + i * 2u;
@if(BINDLESS) {
        let a = wet_weather[wet_indices[slot].weather].footprints[index];
        let b = wet_weather[wet_indices[slot].weather].footprints[index + 1u];
} @else {
        let a = terra_weather.footprints[index];
        let b = terra_weather.footprints[index + 1u];
}
        if a.w <= 0.0 { break; }
        let delta = p.xz - a.xy;
        if abs(p.y - a.z) < 0.006 && abs(dot(delta, b.xy)) < a.w
            && abs(dot(delta, vec2<f32>(-b.y, b.x))) < b.z { return true; }
    }
    return false;
}

fn wet_hash(p: vec2<f32>) -> f32 {
    var h = (bitcast<u32>(i32(p.x)) * 0x8da6b343u) ^ (bitcast<u32>(i32(p.y)) * 0xd8163841u);
    h = (h ^ (h >> 16u)) * 0x7feb352du;
    h = (h ^ (h >> 15u)) * 0x846ca68bu;
    return f32((h ^ (h >> 16u)) & 0x00ffffffu) / 16777216.0;
}
fn wet_noise(p: vec2<f32>) -> f32 {
    let cell = floor(p);
    let f = fract(p);
    let t = f * f * (3.0 - 2.0 * f);
    return mix(mix(wet_hash(cell), wet_hash(cell + vec2<f32>(1.0, 0.0)), t.x),
        mix(wet_hash(cell + vec2<f32>(0.0, 1.0)), wet_hash(cell + vec2<f32>(1.0)), t.x), t.y);
}
// A warped, folded skin. Ropy folds travel with the melt while broken rafts
// gather in the slower bands. All scales are in world metres.
fn molten_skin(p: vec2<f32>, footprint: f32) -> vec3<f32> {
    // Long shear bands move far enough to read across an entire river seen
    // from a cliff. Fine crust and folds fade as the pixel footprint widens.
    let large = wet_noise(p * 0.105);
    let bend = vec2<f32>(large, wet_noise(p * 0.16 + vec2<f32>(11.8, 9.2))) - 0.5;
    let folded = p + 3.7 * bend;
    let stream = wet_noise(folded * vec2<f32>(0.34, 0.61));
    let fine = 1.0 - smoothstep(0.07, 0.50, footprint);
    let grain = (wet_noise(folded * 5.7) - 0.5) * fine;
    let ridges = 0.5 + 0.5 * sin(15.0 * stream + folded.y * 0.98 + large * 3.0 + grain * 0.56);
    let seam = smoothstep(0.56, 0.95, ridges) * (0.44 + 0.52 * stream);
    let cooled = wet_noise(folded * 0.63 + bend) + grain * 0.18;
    let rafts = smoothstep(0.54, 0.74, cooled) * smoothstep(0.39, 0.67, large)
        * (1.0 - smoothstep(0.16, 0.69, seam));
    return vec3<f32>(stream + grain * 0.16, seam, rafts);
}

// Fractured basalt rafts are carried on a slower skin above the sheared melt.
// The difference of the nearest two sites yields fissures that meet at triple points.
fn basalt_raft(p: vec2<f32>, footprint: f32) -> vec3<f32> {
    let warp = vec2<f32>(wet_noise(p * 0.65), wet_noise(p * 0.61 + vec2<f32>(13., 7.))) - 0.5;
    let fractures = vec2<f32>(wet_noise(p * 3.15 + warp), wet_noise(p * 3.42 - warp)) - 0.5;
    let site = (p + 1.35 * warp + 0.24 * fractures) * vec2<f32>(0.73, 1.19);
    let cell = floor(site);
    let local = fract(site);
    var nearest = 8.0;
    var second = 8.0;
    var plate = 0.0;
    for (var z = -1; z <= 1; z++) {
        for (var x = -1; x <= 1; x++) {
            let n = vec2<f32>(f32(x), f32(z));
            let id = cell + n;
            let salt = wet_hash(id);
            let jitter = vec2<f32>(salt, wet_hash(id + vec2<f32>(41., 23.)));
            let delta = n + 0.17 + jitter * 0.66 - local;
            let d = dot(delta, delta);
            if d < nearest {
                second = nearest;
                nearest = d;
                plate = salt;
            } else { second = min(second, d); }
        }
    }
    let edge = sqrt(second) - sqrt(nearest);
    let aa = min(0.15, footprint * 0.58);
    let seam = 1.0 - smoothstep(0.01 - aa, 0.084 + aa, edge);
    let flank = smoothstep(0.036 - aa, 0.27 + aa, edge);
    return vec3<f32>(seam, flank, plate);
}

fn transported_skin(p: vec2<f32>, angle: f32, phase: f32, footprint: f32) -> vec3<f32> {
    let offset = vec2<f32>(cos(angle), sin(angle)) * 11.4;
    let a = molten_skin(p - offset * phase, footprint);
    let b = molten_skin(p - offset * fract(phase + 0.5), footprint);
    return mix(a, b, abs(phase * 2.0 - 1.0));
}

// A pocket briefly tears the skin, exposing its incandescent interior. The
// coarse gas activity also renders on distant terrain without particle emitters.
fn molten_vent_flash(p: vec2<f32>, time: f32, footprint: f32) -> f32 {
    let grid = p / 5.6;
    let cell = floor(grid);
    let seed = wet_hash(cell);
    let offset = 0.23 + 0.54 * vec2<f32>(seed, wet_hash(cell + vec2<f32>(9.0, 21.0)));
    let period = 12.0 + 9.0 * seed;
    let age = fract((time + seed * 61.0) / period) * period;
    let delta = (fract(grid) - offset) * vec2<f32>(5.6, 6.5);
    let radius = 0.10 + 0.46 * smoothstep(0.03, 0.44, age);
    let lip = length(delta) + 0.12 * (wet_noise(p * 3.8) - 0.5);
    let aa = clamp(footprint, 0.05, 0.32);
    let opening = 1.0 - smoothstep(radius - aa, radius + aa, lip);
    return opening * smoothstep(0.0, 0.10, age) * (1.0 - smoothstep(0.40, 1.02, age));
}

fn shore_pulse(p: vec2<f32>, time: f32) -> f32 {
    return smoothstep(-0.35, 0.95, sin(time * 0.48 + wet_noise(p * 0.035) * 1.4));
}

fn authored_grass_top_palette(color: vec3<f32>) -> vec3<f32> {
    // Retain fine painted structure without the broad dark/light patchwork.
    return mix(color, vec3<f32>(0.17, 0.30, 0.045), 0.32);
}

@if(VERTEX_UVS_B)
fn decode_surface_payload(encoded: f32) -> vec4<f32> {
    // Each face stores an even tag plus wetness in [0, 1]. Decode at the
    // middle of the reserved gap so interpolation rounding cannot turn
    // the dry canopy flag (1024) into a full layer of snow.
    let tag = u32(max(encoded + 0.5, 0.0)) >> 1u;
    let wetness = clamp(encoded - f32(tag * 2u), 0.0, 1.0);
    let snow = f32(tag & 255u) / 255.0;
    let snow_sky = f32((tag >> 9u) & 1u);
    let sheds_snow = f32((tag >> 10u) & 1u);
    return vec4<f32>(wetness, snow, snow_sky, sheds_snow);
}

// Height, contact occlusion and albedo variation. World-anchored features survive
// greedy faces, negative coordinates, section reloads and terrain LOD changes.
fn block_profile(p: vec2<f32>, family: f32, upward: f32) -> vec3<f32> {
    let grain = wet_hash(floor(p * 96.0));
    var height = 0.0;
    var contact = 1.0;
    var tint = 1.0;
    if family > 12.5 {
        // Painted opaque construction cubes retain their own albedo/roughness.
        // Tiny world-space grain adds tactile relief without a block outline.
        let fine = wet_noise(p * 42.0 + vec2<f32>(3.7, 19.2));
        height = fine * 0.0007;
        tint = 0.992 + fine * 0.016;
    } else if family > 11.5 {
        let weave_a = sin(p.x * 112.0);
        let weave_b = sin(p.y * 112.0 + 0.35);
        height = (weave_a * weave_b) * 0.0007;
        tint = 0.99 + wet_noise(p * 28.0) * 0.02;
    } else if family > 10.5 {
        let mineral = wet_noise(p * 12.0 + vec2<f32>(5.2, 13.7));
        let fine = wet_noise(p * 48.0);
        height = mineral * 0.0018 + fine * 0.0005;
        contact = 0.985 + mineral * 0.015;
        tint = 0.985 + fine * 0.03;
    } else if family > 9.5 {
        let grain_bend = wet_noise(p * vec2<f32>(2.3, 0.7));
        let fibers = sin(p.x * 78.0 + grain_bend * 2.2);
        height = fibers * 0.0010 + wet_noise(p * 34.0) * 0.0003;
        tint = 0.99 + fibers * 0.008 + wet_noise(p * 18.0) * 0.02;
    } else if family < 1.5 {
        // Low-contrast mineral grain, not a brick grid drawn over the painted stone.
        let mineral = wet_noise(p * 2.7 + vec2<f32>(17.2, 8.6));
        let fracture = abs(wet_noise(p * 6.3 + vec2<f32>(mineral * 0.65)) - 0.5);
        let fault = (1.0 - smoothstep(0.008, 0.035, fracture))
            * smoothstep(0.5, 0.75, mineral);
        height = mineral * 0.005 - fault * 0.001;
        contact = 1.0 - fault * 0.035;
        tint = 0.975 + mineral * 0.05;
    } else if family < 2.5 {
        let q = p * 9.0;
        let soil = wet_hash(floor(q));
        let clod = 1.0 - smoothstep(0.23,0.55,
            length((fract(q)-vec2<f32>(0.5))*vec2<f32>(1.0,0.75+soil*0.5)));
        height = clod * (0.002+soil*0.0015) + grain*0.0003;
        contact = 0.98 + clod*0.02;
        tint = 0.98 + soil*0.04;
    } else if family < 3.5 {
        let turf = wet_noise(p*15.0);
        height = turf*0.0008 + grain*0.00015;
        tint = 0.985 + turf*0.03;
    } else if family < 4.5 {
        let ripple = upward * sin(p.y * 31.0 + sin(p.x * 7.0) * 0.6);
        let grains = wet_noise(p * 64.0 + vec2<f32>(11.7, 4.3));
        let packed = wet_hash(floor(p * 24.0) + vec2<f32>(19.0, 7.0));
        height = ripple * 0.0018 + grains * 0.0012 + grain * 0.00035;
        contact = 0.965 + grains * 0.035;
        tint = 0.96 + grains * 0.055 + packed * 0.025;
    } else {
        let drift = wet_noise(p * 6.0);
        height = drift*0.0025 + grain*0.0003;
        tint = 0.985 + drift*0.025;
    }
    return vec3<f32>(height,contact,tint);
}


@fragment
fn fragment(input: VertexOutput, @builtin(front_facing) front: bool) -> FragmentOutput {
@if(VERTEX_UVS_B) {
@if(BINDLESS) {
    let imprint_slot = mesh[input.instance_index].material_and_lightmap_bind_group_slot & 0xffffu;
    let imprint_family = abs(wet_parameters[wet_indices[imprint_slot].detail].detail.x);
    let imprint_active = wet_weather[wet_indices[imprint_slot].weather].vegetation.w;
    let particle_domain = wet_weather[wet_indices[imprint_slot].weather].particle;
} @else {
    let imprint_slot = 0u;
    let imprint_family = abs(terra_detail.x);
    let imprint_active = terra_weather.vegetation.w;
    let particle_domain = terra_weather.particle;
}
    // Authoritative viscous flow geometry is the only world surface. Its
    // interpolated front and animated material follow the paid fluid transfers.
    if imprint_active > 0.5 && (imprint_family == 4.0 || imprint_family == 5.0) && input.world_normal.y > 0.98
        && imprint_cutout(input.world_position.xyz, imprint_slot) { discard; }
}
@if(VISIBILITY_RANGE_DITHER) {
    visibility_range_dither(input.position, input.visibility_range_dither);
}
    var pbr = pbr_input_from_standard_material(input, front);
@if(VERTEX_COLORS) {
@if(VERTEX_UVS_B) {
    // Vertex alpha is climate metadata, not coverage. Keep the actual shared
    // material opacity: incoming chunks must remain invisible at fade zero.
    pbr.material.base_color.a = terrain_opacity(input);
}
}
    pbr.material.base_color = alpha_discard(pbr.material.flags, pbr.material.alpha_cutoff, pbr.material.base_color);
    apply_decals(&pbr);
@if(VERTEX_UVS_B) {
@if(BINDLESS) {
    let slot = mesh[input.instance_index].material_and_lightmap_bind_group_slot & 0xffffu;
    let indices = wet_indices[slot];
    let terra_detail = wet_parameters[indices.detail].detail;
    let terra_weather = WetWeatherInputs(wet_weather[indices.weather].surface,
        wet_weather[indices.weather].tint, wet_weather[indices.weather].grass,
        wet_weather[indices.weather].vegetation);
}
    // Dry meshes share this material for correct roof shadows, but retain the
    // original StandardMaterial color path without procedural detail work.
    let climate = terra_weather.surface;
    if terra_detail.x == -15.0 {
        let pos = input.world_position.xyz;
        let n = normalize(input.world_normal);
        let top = abs(n.y) > 0.5;
        let coord = select(vec2<f32>(pos.x + pos.z, -pos.y), pos.xz, top);
        let stream = input.uv_b;
        let slope = length(stream);
        let convection = vec2<f32>(0.39 + 0.20 * sin(coord.y * 0.052),
            0.13 + 0.18 * sin(coord.x * 0.065 + 1.1));
        let velocity = select(vec2<f32>(0.04, 1.12), mix(convection,
            0.89 * stream / max(slope, 0.001), smoothstep(0.02, 0.35, slope)), top);
        // Blend two independently moving skins, rather than scaling the UV
        // offset by a rapidly changing corner vector. Even at an abrupt turn
        // or a player-built wall this cannot fold a triangle's texture over.
        let phase = fract(globals.time / 17.0);
        let footprint = max(length(dpdx(coord)), length(dpdy(coord)));
        let step_angle = 0.78539816;
        let heading = atan2(velocity.y, velocity.x + 0.00001) / step_angle;
        let angle = floor(heading) * step_angle;
        let blend = smoothstep(0.08, 0.92, fract(heading));
        let a = transported_skin(coord, angle, phase, footprint);
        var skin = a;
        if blend > 0.0 {
            skin = mix(a, transported_skin(coord, angle + step_angle, phase, footprint), blend);
        }
        let opening = select(0.0, molten_vent_flash(coord, globals.time, footprint), top);
        let raft = basalt_raft(coord - globals.time * select(vec2<f32>(0.0, 0.14), vec2<f32>(0.062, -0.031), top), footprint);
        let current_fold = smoothstep(0.22, 0.74, skin.y);
        let banks = wet_noise(coord * 0.22 + vec2<f32>(globals.time * 0.018, 4.7));
        // Cooling is patchy: broad molten channels sweep between groups of
        // rafts, while individual broken plates drift along their banks.
        let cooling = smoothstep(0.35, 0.66, banks * 0.64 + raft.z * 0.28 + skin.x * 0.08);
        let crust = cooling * raft.y * (1.0 - 0.67 * current_fold) * (1.0 - opening);
        let heat = clamp(0.26 + 0.52 * current_fold + raft.x * 0.43 * cooling + opening * 0.78, 0.0, 1.0);
        let red = vec3<f32>(1.04, 0.074, 0.005);
        let amber = vec3<f32>(2.25, 0.41, 0.021);
        let liquid = mix(mix(red, amber, smoothstep(0.21, 0.77, heat)),
            vec3<f32>(3.05, 1.05, 0.16), smoothstep(0.73, 1.0, heat));
        let basalt = mix(vec3<f32>(0.038, 0.013, 0.017), vec3<f32>(0.13, 0.039, 0.027), raft.z);
        pbr.material.base_color = vec4<f32>(mix(liquid * 0.054, basalt, crust), 1.0);
        pbr.material.emissive = vec4<f32>(mix(liquid, basalt * 0.30, crust * (2.0 - crust)), 0.0);
        pbr.material.perceptual_roughness = mix(0.32, 0.89, crust);
        // The same height signal drives highlights on both banks and falls.
        let derivative = dpdx(pos);
        let cross_derivative = dpdy(pos);
        let r1 = cross(cross_derivative, n);
        let r2 = cross(n, derivative);
        let det = dot(derivative, r1);
        let ridge = (skin.x * 0.038 + skin.y * 0.026 + crust * 0.085);
        let tilt = (dpdx(ridge) * r1 + dpdy(ridge) * r2) * sign(det) / max(abs(det), 0.000001);
        pbr.N = normalize(n - tilt / max(1.0, length(tilt) * 2.5));
    }
    if terra_detail.x == -14.0 && input.uv_b.y < -3.5 {
        // Slow travelling capillary folds, anchored in world space across cells.
        // Surface volume stays authoritative; animated reflection is continuous.
        let p = input.world_position.xz;
        let time = globals.time * 0.65;
        let a = sin(p.x * 5.7 + sin(p.y * 3.1 - time) * 0.8 - time);
        let b = cos(p.y * 6.3 + sin(p.x * 3.7 + time) * 0.6 - time * 0.8);
        let top = max(normalize(input.world_normal).y, 0.0);
        pbr.N = normalize(pbr.N + vec3<f32>(a, 0.0, b) * 0.13 * top);
        let sheen = sin(p.x * 9.1 + p.y * 6.7 - time * 1.7) * 0.025;
        pbr.material.base_color = vec4<f32>(pbr.material.base_color.rgb * (0.97 + sheen), pbr.material.base_color.a);
        pbr.material.perceptual_roughness = 0.18 + 0.035 * a;
    }
    if terra_detail.x == -7.0 && input.uv_b.y < -2.5 {
        // Viscous motion changes the reflected normal, never the collision
        // height. World anchoring keeps adjacent films continuous at chunk edges.
        let cured = clamp(input.uv_b.x, 0.0, 1.0);
        let liquid = 1.0 - cured;
        let p = input.world_position.xz;
        let phase = globals.time * 0.22;
        let fold = sin(p.x * 8.1 + sin(p.y * 3.7 - phase) * 0.65 + phase);
        let cross_fold = cos(p.y * 7.3 + sin(p.x * 4.2 + phase) * 0.55 - phase);
        let top = max(normalize(input.world_normal).y, 0.0);
        pbr.N = normalize(pbr.N + vec3<f32>(fold, 0.0, cross_fold) * 0.045 * liquid * top);
        pbr.material.perceptual_roughness = mix(0.16, 0.88, cured);
        pbr.material.base_color = vec4<f32>(pbr.material.base_color.rgb * mix(0.72, 1.0, cured),
            pbr.material.base_color.a);
    }
    var calendar_turf = false;
    if terra_detail.x == -6.0 || terra_detail.x == -8.0 || terra_detail.x == -9.0 || terra_detail.x == -16.0 {
        var vertex_tint = vec3<f32>(1.0);
@if(VERTEX_COLORS) {
        vertex_tint = max(input.color.rgb, vec3<f32>(0.0001));
}
        let source_color = pbr.material.base_color.rgb / vertex_tint;
        let green_texel = source_color.g > source_color.r * 1.12
            && source_color.g > source_color.b * 1.12;
        // Use geometry, not the normal map, and exclude horizontal lips on sides.
        let top_face = normalize(input.world_normal).y > 0.86
            && abs(input.world_position.y - round(input.world_position.y)) < 0.035;
        let side_face = abs(normalize(input.world_normal).y) < 0.86;
        // Vertex color carries the grass climate and the local ground shading.
        // Keep the latter on exposed earth without dyeing the entire bank.
        let soil_shade = min(1.0, dot(vertex_tint, vec3<f32>(0.2126, 0.7152, 0.0722)));
        if terra_detail.x == -16.0 {
            calendar_turf = top_face || green_texel;
            if !calendar_turf {
                pbr.material.base_color = vec4<f32>(source_color * soil_shade, pbr.material.base_color.a);
            }
        }
        if terra_detail.x == -6.0 && green_texel && (top_face || side_face) {
            calendar_turf = true;
            pbr.material.base_color = vec4<f32>(authored_grass_top_palette(source_color)
                * vertex_tint, pbr.material.base_color.a);
        }
        if terra_detail.x == -6.0 && side_face && !green_texel {
            pbr.material.base_color = vec4<f32>(source_color * soil_shade, pbr.material.base_color.a);
        }
        if terra_detail.x == -8.0 || terra_detail.x == -9.0 {
            // Spirit/Blood turf used to bypass the climate field and jump at
            // the block-ID threshold. Normalize the paint, retaining every
            // grain/vein, then apply the same interpolated tint as meadow turf.
            let spirit = terra_detail.x == -8.0;
            let cap_texel = select(source_color.b > source_color.g * 1.24,
                source_color.g > source_color.r * 1.08 && source_color.b > source_color.r * 1.04,
                spirit);
            let turf = top_face || (side_face && cap_texel);
            calendar_turf = turf;
            if top_face || side_face {
                let reference = select(vec3<f32>(0.423243, 0.103447, 0.157820),
                    vec3<f32>(0.218538, 0.278136, 0.261420), spirit);
                let soil_reference = select(vec3<f32>(0.205716, 0.087239, 0.096256),
                    vec3<f32>(0.223032, 0.145819, 0.211654), spirit);
                let meadow_turf = vec3<f32>(0.155556, 0.275173, 0.033548);
                let meadow_soil = vec3<f32>(0.245898, 0.130539, 0.055692);
                let normalized = source_color * select(meadow_soil / soil_reference,
                    meadow_turf / reference, turf);
                pbr.material.base_color = vec4<f32>(normalized * vertex_tint,
                    pbr.material.base_color.a);
            }
        }
    }
    // Select living turf before biome recoloring. Cyan and crimson grass must
    // follow the same calendar as green turf; soil keeps its mineral albedo.
    if calendar_turf {
        pbr.material.base_color = vec4<f32>(pbr.material.base_color.rgb * terra_weather.grass.rgb,
            pbr.material.base_color.a);
    }
    if terra_detail.y < 0.5 && terra_detail.x != -14.0 && terra_detail.x != -15.0 {
        pbr.N = normalize(input.world_normal);
    }
    if terra_detail.x > 0.5 {
        let n = pbr.N;
        let absolute = abs(n);
        var uv = input.world_position.xy;
        if absolute.y > max(absolute.x,absolute.z) { uv = input.world_position.xz; }
        else if absolute.x > absolute.z { uv = input.world_position.zy; }
        let footprint = max(length(dpdx(uv)),length(dpdy(uv)));
        let detail_fade = 1.0 - smoothstep(0.012,0.11,footprint);
        // Most terrain pixels are beyond fine relief distance. Skip all noise
        // there, and when both detail outputs are disabled. Only the pure
        // profile work branches: derivatives stay in the reconverged scope.
        var profile = vec3<f32>(0.0, 1.0, 1.0);
        if detail_fade > 0.0001 && (terra_detail.y > 0.0 || terra_detail.z > 0.0) {
            profile = block_profile(uv,terra_detail.x,smoothstep(0.72, 0.94, input.world_normal.y));
        }
        let height = profile.x * detail_fade;
        let dx = dpdx(input.world_position.xyz);
        let dy = dpdy(input.world_position.xyz);
        let r1 = cross(dy,n);
        let r2 = cross(n,dx);
        let determinant = dot(dx,r1);
        let gradient = (dpdx(height)*r1+dpdy(height)*r2) / max(abs(determinant),0.00000001) * sign(determinant);
        pbr.N = normalize(n-gradient*terra_detail.y*terra_detail.w*0.65);
        pbr.material.base_color = vec4<f32>(pbr.material.base_color.rgb
            * mix(1.0,profile.y*profile.z,terra_detail.z*detail_fade),pbr.material.base_color.a);
        // Natural terrain remains matte; worked surfaces keep authored finish.
        if terra_detail.x < 6.0 {
            pbr.material.perceptual_roughness = max(pbr.material.perceptual_roughness,0.86);
        }
    }
    if terra_detail.x != -15.0 {
    // The mesher carries authoritative, roof-aware surface water in UV1.
    // Indoor stone stays matte even while the surrounding biome is raining.
    let exposed = clamp(input.uv_b.y, 0.0, 1.0);
    let shore = clamp(input.uv_b.y - 1.0, 0.0, 1.0);
    let saved = decode_surface_payload(input.uv_b.x);
    let saved_water = saved.x;
    let saved_snow = saved.y;
    let snow_sky_override = saved.z;
    let sheds_snow = saved.w;
    var amount = max(saved_water, climate.x * exposed);
    // Negative exposure is an explicit submerged surface, not a dry indoor face.
    // Even a previously saved rain condition must not turn the lake bed glossy.
    if input.uv_b.y < -0.5 { amount = 0.0; }
    // During rainfall every exposed face follows the same smooth world clock,
    // not the order in which budgeted column snapshots happen to finish.
    if exposed > 0.5 && climate.y > 0.05 { amount = climate.x; }
    let p = input.world_position.xz;
    let footprint = max(length(dpdx(p)), length(dpdy(p)));
    if amount > 0.001 || shore > 0.001 {
    // World-space basins span faces/sections; no cell hash and no whole-block tint.
    let basin = wet_noise(p * 0.72) * 0.72 + wet_noise(p * 2.7 + vec2<f32>(17.0, 31.0)) * 0.28;
    let coverage = smoothstep(basin - 0.075, basin + 0.075, amount * 0.88);
    let retained_wash = max(shore_pulse(p, globals.time), shore_pulse(p, globals.time - 2.4)) * shore;
    let wet = max(coverage * amount, retained_wash * 0.82);
    let upward = smoothstep(0.05, 0.85, pbr.N.y);
    let film = wet * mix(0.22, 1.0, upward);
    pbr.material.base_color = vec4<f32>(pbr.material.base_color.rgb * (1.0 - film * 0.22), pbr.material.base_color.a);
    // Broad damp sheen, never a metallic mirror or glowing rock surface.
    pbr.material.perceptual_roughness = mix(pbr.material.perceptual_roughness, 0.19, film * film);
    pbr.material.reflectance = mix(pbr.material.reflectance, vec3<f32>(0.62), film);
    let ripple = sin(length(fract(p * 1.6) - vec2<f32>(0.5)) * 42.0 - globals.time * 9.0)
        * climate.y * film * upward * (1.0 - smoothstep(0.08, 0.45, footprint));
    pbr.N = normalize(pbr.N + vec3<f32>(ripple * 0.018, 0.0, ripple * 0.012));
    }
    // In ordinary dry terrain the mask is exactly zero, including on grass
    // fringes and under trees.
    if saved_snow > 0.0 || (terra_weather.vegetation.y > 0.0 && terra_weather.grass.w > 0.0) {
        var frost = select(0.0, 1.0, saved_snow > 0.0);
@if(VERTEX_COLORS) {
        // Opaque terrain alpha carries local climate, including through Unorm8 packing.
        if input.color.a > 0.0 && input.color.a < 1.0 {
            let temperature = ((input.color.a * 255.0 - 2.0) / 251.0) * 128.0 - 64.0
                + terra_weather.tint.w;
            frost = 1.0 - smoothstep(-1.0, 3.0, temperature);
        }
}
        // Natural deciduous crowns can shed while the original rain roof remains intact.
        let snow_sky = max(exposed, snow_sky_override);
        // Real worlds use local authority only. Global frost is an explicit isolated-gallery preview.
        let preview_snow = terra_weather.grass.w * frost * snow_sky * clamp(terra_weather.vegetation.y, 0.0, 1.0);
        let snow_amount = max(saved_snow, preview_snow) * (1.0 - sheds_snow);
        let grass_fringe = select(0.0, 1.0, (abs(terra_detail.x) == 3.0 || terra_detail.x == -6.0)
            && pbr.material.base_color.g > pbr.material.base_color.r * 1.12);
        let snow_cover = max(smoothstep(0.0, 0.95, snow_amount) * smoothstep(0.15, 0.65, pbr.N.y),
            grass_fringe * smoothstep(0.0, 0.10, snow_amount));
        if snow_cover > 0.0 {
            // Texture changes albedo only: complete cover never contains grass-shaped holes.
            let grain = 0.96 + wet_noise(p * 7.0) * 0.04;
            pbr.material.base_color = vec4<f32>(
                mix(pbr.material.base_color.rgb, vec3<f32>(0.88, 0.91, 0.95) * grain, snow_cover),
                pbr.material.base_color.a);
            pbr.material.perceptual_roughness = mix(pbr.material.perceptual_roughness, 0.92, snow_cover);
            pbr.material.reflectance = mix(pbr.material.reflectance, vec3<f32>(0.45), snow_cover);
        }
    }
    }
}
@if(PREPASS_PIPELINE) {
    return deferred_output(input, pbr);
} @else {
    var out: FragmentOutput;
    if (pbr.material.flags & STANDARD_MATERIAL_FLAGS_UNLIT_BIT) == 0u {
        out.color = apply_pbr_lighting(pbr);
    } else { out.color = pbr.material.base_color; }
    out.color = main_pass_post_lighting_processing(pbr, out.color);
    return out;
}
}
