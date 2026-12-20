import { collection, getDocs, limit, or, query, where } from 'firebase/firestore';

const GLOBAL_CATALOG_STORAGE_KEY = 'zion_global_catalog_cache_v1';
export const GLOBAL_CATALOG_CACHE_TTL_MS = 30 * 60 * 1000; // 30 minutos

let memoryGlobalCatalog = null; // { ts: number, songs: Array }
let inflightGlobalCatalogPromise = null;

function extractTimestampMs(val) {
    if (!val) return 0;
    if (typeof val === 'number' && Number.isFinite(val)) return val;
    if (typeof val?.toMillis === 'function') {
        try { return val.toMillis(); } catch { return 0; }
    }
    if (typeof val?.seconds === 'number') return val.seconds * 1000;
    return 0;
}

/**
 * Compacta un track para guardar en setlists o caché local sin campos basura ni undefined.
 */
function compactTrackForSetlist(tr) {
    if (!tr || typeof tr !== 'object') return null;
    const out = {};
    if (tr.name !== undefined) out.name = tr.name;
    if (tr.url !== undefined) out.url = tr.url;
    if (tr.normalizedReady !== undefined) out.normalizedReady = Boolean(tr.normalizedReady);
    if (tr.normalizedUrl) out.normalizedUrl = tr.normalizedUrl;
    if (tr.isWaveformSource !== undefined) out.isWaveformSource = Boolean(tr.isWaveformSource);
    if (tr.previewUrl) out.previewUrl = tr.previewUrl;
    if (tr.cacheKey) out.cacheKey = tr.cacheKey;
    if (tr.isDownloaded !== undefined) out.isDownloaded = Boolean(tr.isDownloaded);
    return out;
}

/**
 * Reduce el objeto `song` al mínimo indispensable antes de guardarlo en `setlists/{id}`.
 * Evita acercarse al límite de 1 MiB por documento en Firestore cuando un setlist tiene muchas canciones.
 * Mantiene todos los campos de reproducción, tono, BPM, marcadores y pistas.
 */
export function compactSongForSetlist(song) {
    if (!song || typeof song !== 'object') return song;
    const out = {
        id: song.id,
        name: song.name || 'Sin título',
    };

    const scalarFields = [
        'artist',
        'key',
        'musicalKey',
        'tono',
        'tone',
        'tempo',
        'bpm',
        'timeSignature',
        'duration',
        'coverUrl',
        'isGlobal',
        'formatVersion',
        'isLocal',
        'downloaded',
        'previewMixLocalPath',
        'folderId',
        'userEmail',
    ];
    for (const field of scalarFields) {
        if (song[field] !== undefined && song[field] !== null && song[field] !== '') {
            out[field] = song[field];
        }
    }

    if (Array.isArray(song.markers) && song.markers.length > 0) {
        out.markers = song.markers;
    }

    if (Array.isArray(song.tracks)) {
        out.tracks = song.tracks.map(compactTrackForSetlist).filter(Boolean);
    }

    return out;
}

/**
 * Prepara una canción del catálogo Global para guardarla en localStorage (sin Timestamps ni blobs pesados).
 */
function compactSongForCatalogCache(song) {
    const base = compactSongForSetlist(song);
    const createdAtMs = song.createdAtMs ?? extractTimestampMs(song.createdAt);
    if (createdAtMs) base.createdAtMs = createdAtMs;
    if (song.forSale !== undefined) base.forSale = Boolean(song.forSale);
    if (song.price !== undefined) base.price = song.price;
    if (song.status !== undefined) base.status = song.status;
    return base;
}

export function sortCatalogNewestFirst(songs) {
    return [...(songs || [])].sort((a, b) => {
        const ta = a.createdAtMs ?? extractTimestampMs(a.createdAt);
        const tb = b.createdAtMs ?? extractTimestampMs(b.createdAt);
        return tb - ta;
    });
}

export function getCachedGlobalCatalog({ maxAgeMs = GLOBAL_CATALOG_CACHE_TTL_MS } = {}) {
    const now = Date.now();
    if (memoryGlobalCatalog && Array.isArray(memoryGlobalCatalog.songs)) {
        const fresh = (now - memoryGlobalCatalog.ts) < maxAgeMs;
        return { songs: memoryGlobalCatalog.songs, fresh, ts: memoryGlobalCatalog.ts };
    }
    try {
        if (typeof localStorage === 'undefined') return null;
        const raw = localStorage.getItem(GLOBAL_CATALOG_STORAGE_KEY);
        if (!raw) return null;
        const parsed = JSON.parse(raw);
        if (!parsed || !Array.isArray(parsed.songs)) return null;
        memoryGlobalCatalog = { ts: Number(parsed.ts) || 0, songs: parsed.songs };
        const fresh = (now - memoryGlobalCatalog.ts) < maxAgeMs;
        return { songs: memoryGlobalCatalog.songs, fresh, ts: memoryGlobalCatalog.ts };
    } catch {
        return null;
    }
}

function saveGlobalCatalogCache(songs) {
    const ts = Date.now();
    const compact = songs.map(compactSongForCatalogCache);
    memoryGlobalCatalog = { ts, songs: compact };
    try {
        if (typeof localStorage !== 'undefined') {
            localStorage.setItem(GLOBAL_CATALOG_STORAGE_KEY, JSON.stringify({ ts, songs: compact }));
        }
    } catch (e) {
        // localStorage lleno o deshabilitado: al menos queda en memoria para esta sesión
        console.warn('[Global catalog cache] localStorage skipped:', e?.message || e);
    }
    return compact;
}

/**
 * Obtiene el catálogo Global VIP desde caché (memoria / localStorage) con TTL de 30 min.
 * Deduplica llamadas simultáneas y cae al caché vencido si Firestore falla (ej. quota exceeded / offline).
 */
export async function fetchGlobalCatalogCached({
    db,
    isNative = false,
    forceRefresh = false,
    maxAgeMs = GLOBAL_CATALOG_CACHE_TTL_MS,
}) {
    const cached = getCachedGlobalCatalog({ maxAgeMs });
    if (!forceRefresh && cached?.fresh) {
        return cached.songs;
    }

    if (inflightGlobalCatalogPromise) {
        return inflightGlobalCatalogPromise;
    }

    inflightGlobalCatalogPromise = (async () => {
        try {
            const qMT = query(
                collection(db, 'songs'),
                where('tracks', '!=', null),
                limit(isNative ? 600 : 800)
            );
            const qG = query(
                collection(db, 'songs'),
                or(
                    where('isGlobal', '==', true),
                    where('forSale', '==', true)
                ),
                limit(400)
            );
            const [snapMT, snapG] = await Promise.all([getDocs(qMT), getDocs(qG)]);
            const byId = new Map();
            snapMT.forEach((d) => byId.set(d.id, { id: d.id, ...d.data() }));
            snapG.forEach((d) => {
                if (!byId.has(d.id)) byId.set(d.id, { id: d.id, ...d.data() });
            });
            const sorted = sortCatalogNewestFirst(Array.from(byId.values()));
            return saveGlobalCatalogCache(sorted);
        } catch (err) {
            if (cached?.songs?.length) {
                console.warn('[Global catalog] Firestore falló, usando caché local:', err?.message || err);
                return cached.songs;
            }
            throw err;
        } finally {
            inflightGlobalCatalogPromise = null;
        }
    })();

    return inflightGlobalCatalogPromise;
}
