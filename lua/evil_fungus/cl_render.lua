-- Lighting is baked into vertex colours; the cubemap on top, masked by the texture's alpha, is the grease.
local function Skin(name, texture, sheen)
	return CreateMaterial(name, "UnlitGeneric", {
		["$basetexture"] = texture,
		["$vertexcolor"] = 1,
		["$nocull"] = 1,
		["$envmap"] = "env_cubemap",
		["$basealphaenvmapmask"] = 1,
		["$envmaptint"] = sheen,
		["$envmapcontrast"] = 1,
		["$envmapsaturation"] = 0.4,
	})
end

local MAT = Skin("evil_fungus_fiber", "evil_fungus/fiber", "[.3 .28 .24]")
local FLESH = Skin("evil_fungus_flesh", "evil_fungus/flesh", "[.75 .7 .72]")
-- The hardened skin reuses HL2's cave rock wall instead of shipping a dense texture of its own.
local DENSE = Skin("evil_fungus_dense", "nature/rockwall_cave02a_dx8", "[.22 .19 .16]")
-- The rock wall is grey stone, so its vertex colours are pulled down into the mat's dark brown-red.
local DENSE_TINT = { 0.62, 0.34, 0.26 }

local LEVELS = 15
local SEGMENTS = 2
-- Plain mat strands are three-sided: a flat face down on the surface and a ridge along the top.
local ROOT_SIDES = 3
local R_THIN, R_THICK = 0.5, 3.2
local TAPER = 0.7
local LIFT = 0.45
local BEND = 0.35
local WIGGLE = 0.12
local MAX_RANGE = 16000
-- Cameras and mirrors can't be assumed to share the player's zoom, so they get this flat range and full detail.
local LEGACY_RANGE = 6000
-- Past the depth where strands under RIBBON_LEVEL are thinner than a pixel, a chunk draws every strand as a flat
-- ribbon instead of a tube. Past the same for MERGE_LEVEL, a cell draws its chunks' ribbons as one merged mesh.
-- Nothing is dropped on the way, every strand is drawn as something until the whole cell is gone.
local RIBBON_LEVEL = 4
local MERGE_LEVEL = 9
-- Seconds between rebuilds of a cell's merged ribbons, so a colony growing far off isn't rebuilt every frame.
local RIBBON_EVERY = 0.5
-- Past the merge line a cell also draws a stain under its ribbons: its strands binned into squares STAIN_GRID
-- across, one web-textured quad per square. Strands that far are under a pixel, so a stain is what a covered
-- stretch really looks like, and it lasts as far as the view goes instead of a whole cell popping off at once.
local STAIN_GRID = 32
local STAIN_LIFT = 2
-- The web texture is far paler than the strands' own, so the stain is darkened this much to sit with the ribbons.
local STAIN_SHADE = 0.4
-- Under this quality, merged cells hidden behind something are found with an occlusion test and skipped.
-- It runs rarely, so a cell coming out from behind a building can take up to OCCLUDE_EVERY to show.
local OCCLUDE_BELOW = 0.35
local OCCLUDE_EVERY = 0.75
-- A test's answer comes a frame late, so each one runs this many frames in a row and keeps the last.
local OCCLUDE_FRAMES = 2
-- Units a ribbon sits above a tube's lift. Seen from this far, the depth buffer is too coarse for any less.
local RIBBON_LIFT = 1
local LOD_SLACK = 0.12
local LAZY_MS = 1
-- A chunk that lost strands is rebuilt before it draws again, and this is how long a pass may spend on that.
local INVALID_MS = 2
local BUILD_MS = 1.5
local MAX_CHUNK_EDGES = 1500
local MAX_CHUNK_QUADS = 8000
local SHAPES_PER_BUILD = 24
local BODY_MS = 1.5
local BODY_NODES = 500
local BODY_CELL = 48
local BODY_PICK = 0.1
local STRAIGHT = 0.3
-- A cell whose body strands look this many pixels wide gets the band's sides and bends, and is rebuilt every pulse seconds. See Evil.Band
local BODY_LOD = {
	{ px = 7, sides = 6, segments = 2, pulse = 0.1 },
	{ px = 3, sides = 4, segments = 1, pulse = 0.25 },
	{ px = 0, sides = 3, segments = 1, pulse = 0.5 },
}
-- A body strand's width when working out a cell's band, and how far its strands can reach from the cell's middle.
local BODY_NOM = 6
local BODY_CELL_R = 72
-- Seconds a cell that fell out of the nearest keeps its mesh, so cells on the edge aren't rebuilt every other pick.
local BODY_KEEP = 1
local BODY_R = 2.2
local BODY_SHOW = 6
local BODY_GONE = 0.01
local PULSE, PULSE_RATE, PULSE_SPREAD = 0.15, 2.5, 0.9
local SHADE_LOW = 0.55
local TEX_STRETCH = 1.4
local WEB_HALF = 40
local WEB_FULL = 10
local WEB_GRID = 2
local WEB_REACH = 16
local WEB_FACING = 0.5
local WEB_LIFT = 0.5
local WEB_VARIANTS = 4
local WEB_INSET = 0.004
-- A chunk stops drawing its own sheets, and the cell draws one merged mesh of them instead, once a sheet is
-- narrower on screen than this many pixels. Purely a draw-call saving: the merged mesh holds the same quads.
local WEB_MIN_PX = 12
local VEIN_SHOWN = 4

local WEB = CreateMaterial("evil_fungus_web", "UnlitGeneric", {
	["$basetexture"] = "evil_fungus/web",
	["$vertexcolor"] = 1,
	["$alphatest"] = 1,
	["$alphatestreference"] = 0.5,
	["$nocull"] = 1,
})
-- The web sheets' look, for a cell's stain. $decal biases it toward the camera, since it's seen from so far that
-- a few units of lift lose to the depth buffer.
-- Blended, not alpha tested: far off the texture's small mips average its threads into the gaps, and an alpha test
-- would drop the whole stain at once. Blended, it just fades.
local STAIN = CreateMaterial("evil_fungus_stain_blended", "UnlitGeneric", {
	["$basetexture"] = "evil_fungus/web",
	["$vertexcolor"] = 1,
	["$translucent"] = 1,
	["$nocull"] = 1,
	["$decal"] = 1,
})

local cv_stats = CreateClientConVar("evil_fungus_stats", "0", false, false, "Show how much of the fungus is being drawn. evil_cost shows how long it takes")
local cv_pixels = CreateClientConVar("evil_fungus_min_pixels", "0.5", true, false, "Strands thinner than this many pixels on screen aren't drawn")
local cv_cull = CreateClientConVar("evil_fungus_cull", "1", false, false, "Debug: 0 draws everything in range, whatever the view or size, to see what culling saves")

-- Reports the time since since to evil_cost, and returns now to time the next part from.
function EvilFungus.Measure(name, since)
	local t = SysTime()
	Evil.Cost(name, t - since)
	return t
end

local ROOT, VEIN, BODY_THIN, BODY_THICK = {}, {}, {}, {}
local PALETTE = {
	{ ROOT, 175, 165, 150 }, { VEIN, 200, 175, 140 }, { BODY_THIN, 200, 185, 180 }, { BODY_THICK, 140, 95, 105 },
}
local tinted

local function Tint()
	local r, g, b = EvilFungus.Settings:Color("color")
	local v = r * 65536 + g * 256 + b
	if v == tinted then return false end
	tinted = v
	for _, p in ipairs(PALETTE) do
		p[1][1], p[1][2], p[1][3] = p[2] * r / 255, p[3] * g / 255, p[4] * b / 255
	end
	return true
end
Tint()

timer.Create("EvilFungusTint", 1, 0, function()
	if not Tint() or not EvilFungus.Client then return end
	for _, node in pairs(EvilFungus.Client.nodes or {}) do node.sheet = nil end
	for _, chunk in pairs(EvilFungus.Client.chunks or {}) do EvilFungus.Client.Stale(chunk, 0) end
	for _, rag in ipairs(ents.FindByClass("prop_ragdoll*")) do
		if rag.EvilFungusMesh then
			rag.EvilFungusMesh:Destroy()
			rag.EvilFungusMesh = nil
		end
	end
end)

local function Hash(i)
	local x = math.sin(i * 12.9898) * 43758.5453
	return x - math.floor(x)
end

local function Light(node)
	local l = node.light
	if l then return l end
	local c = render.ComputeLighting(node.pos + node.normal * 3, node.normal)
	l = math.min(1.5, 0.1 + math.sqrt((c.x + c.y + c.z) / 3) * 1.25)
	node.light = l
	return l
end

-- Meshes built before a reload may be in another vertex format, so everything is rebuilt.
for _, chunk in pairs(EvilFungus.Client and EvilFungus.Client.chunks or {}) do
	if chunk.mesh then chunk.mesh:Destroy() end
	if chunk.ribbons then chunk.ribbons:Destroy() end
	if chunk.denseMesh then chunk.denseMesh:Destroy() end
	if chunk.denseRibbons then chunk.denseRibbons:Destroy() end
	if chunk.webMesh then chunk.webMesh:Destroy() end
	if chunk.bodyMesh then chunk.bodyMesh:Destroy() end
	if chunk.bodyDenseMesh then chunk.bodyDenseMesh:Destroy() end
	chunk.mesh, chunk.ribbons, chunk.denseMesh, chunk.denseRibbons, chunk.webMesh, chunk.webSheets, chunk.bodyMesh, chunk.bodyDenseMesh, chunk.bodyBuilt = nil, nil, nil, nil, nil, nil, nil, nil, nil
	EvilFungus.Client.Stale(chunk, 0)
end
for _, cell in pairs(EvilFungus.Client and EvilFungus.Client.cells or {}) do
	if cell.ribbons then cell.ribbons:Destroy() end
	if cell.denseRibbons then cell.denseRibbons:Destroy() end
	if cell.farWeb then cell.farWeb:Destroy() end
	if cell.stain then cell.stain:Destroy() end
	cell.ribbons, cell.denseRibbons, cell.farWeb, cell.stain, cell.webStale = nil, nil, nil, nil, true
end
for _, cell in pairs(EvilFungus.Client and EvilFungus.Client.bodyCells or {}) do
	if cell.bodyMesh then cell.bodyMesh:Destroy() end
	if cell.bodyDenseMesh then cell.bodyDenseMesh:Destroy() end
	cell.bodyMesh, cell.bodyDenseMesh, cell.bodyBuilt = nil, nil, nil
end
for _, rag in ipairs(ents.FindByClass("prop_ragdoll*")) do
	if rag.EvilFungusMesh then
		rag.EvilFungusMesh:Destroy()
		rag.EvilFungusMesh = nil
	end
end

-- Corners round a strand, starting half a side round from straight up unless ridged, which puts a corner
-- straight up instead (and, for three sides, a flat face straight down).
local trig = {}
local function Trig(sides, ridged)
	local key = ridged and -sides or sides
	local t = trig[key]
	if not t then
		t = { c = {}, s = {} }
		local phase = ridged and 0 or 0.5
		for k = 0, sides - 1 do
			local a = (k + phase) / sides * math.pi * 2
			t.c[k], t.s[k] = math.cos(a), math.sin(a)
		end
		trig[key] = t
	end
	return t
end

-- Every ring vertex goes into two to four quads, so its position, normal and colour are worked out once, as the ring is laid.
local rp, rn, rr, rg, rb, rv = { {}, {} }, { {}, {} }, { {}, {} }, { {}, {} }, { {}, {} }, {}
local Position, Normal, TexCoord, Colour, Advance = mesh.Position, mesh.Normal, mesh.TexCoord, mesh.Color, mesh.AdvanceVertex

local function Vert(ring, k, u)
	Position(rp[ring][k])
	Normal(rn[ring][k])
	TexCoord(0, u, rv[ring])
	Colour(rr[ring][k], rg[ring][k], rb[ring][k], 255)
	Advance()
end

-- The texture wraps once around a strand and repeats along it once per circumference, so wrinkles keep their shape on thick and thin.
local function Quads(prev, ring, sides)
	for k = 0, sides - 1 do
		local u, u2 = k / sides, (k + 1) / sides
		local k2 = (k + 1) % sides
		Vert(prev, k, u)
		Vert(prev, k2, u2)
		Vert(ring, k2, u2)
		Vert(ring, k, u)
	end
end

local function Ring(ring, px, py, pz, vx, vy, vz, wx, wy, wz, r, light, tr, sides, cr, cg, cb)
	local P, N, R, G, B = rp[ring], rn[ring], rr[ring], rg[ring], rb[ring]
	for k = 0, sides - 1 do
		local c, s = tr.c[k], tr.s[k]
		local ox, oy, oz = vx * c + wx * s, vy * c + wy * s, vz * c + wz * s
		local p = P[k]
		if not p then
			p = Vector()
			P[k], N[k] = p, Vector()
		end
		p:SetUnpacked(px + ox * r, py + oy * r, pz + oz * r)
		N[k]:SetUnpacked(ox, oy, oz)
		local shade = light * (SHADE_LOW + (1 - SHADE_LOW) * math.max(0, c))
		R[k], G[k], B[k] = math.min(255, cr * shade), math.min(255, cg * shade), math.min(255, cb * shade)
	end
end

-- One strand as a short tube bowed around corners and wavering a little, radius ra at its old end and rb at its new one.
local function Tube(e, ra, rb, sides, cr, cg, cb, segments, ridged)
	segments = segments or SEGMENTS
	local a, b = e.a, e.b
	local na, nb = a.normal, b.normal
	local la, lb = Light(a), Light(b)
	local ax, ay, az = a.pos.x + na.x * ra * LIFT, a.pos.y + na.y * ra * LIFT, a.pos.z + na.z * ra * LIFT
	local bx, by, bz = b.pos.x + nb.x * rb * LIFT, b.pos.y + nb.y * rb * LIFT, b.pos.z + nb.z * rb * LIFT

	local ux, uy, uz = na.x + nb.x, na.y + nb.y, na.z + nb.z
	local ul = math.sqrt(ux * ux + uy * uy + uz * uz)
	if ul < 1e-3 then ux, uy, uz, ul = na.x, na.y, na.z, 1 end
	ux, uy, uz = ux / ul, uy / ul, uz / ul

	local dx, dy, dz = bx - ax, by - ay, bz - az
	local len = math.sqrt(dx * dx + dy * dy + dz * dz)
	local sx, sy, sz = dy * uz - dz * uy, dz * ux - dx * uz, dx * uy - dy * ux
	local sl = math.sqrt(sx * sx + sy * sy + sz * sz)
	if sl > 1e-6 then sx, sy, sz = sx / sl, sy / sl, sz / sl end

	local bend = (1 - na:Dot(nb)) * len * BEND
	local wig = (Hash(e.eid) - 0.5) * 2 * WIGGLE * len
	local cx = (ax + bx) * 0.5 + ux * bend + sx * wig
	local cy = (ay + by) * 0.5 + uy * bend + sy * wig
	local cz = (az + bz) * 0.5 + uz * bend + sz * wig

	local tr = Trig(sides, ridged)
	local vScale = 1 / (math.pi * (ra + rb) * TEX_STRETCH)
	local v, lx, ly, lz = Hash(e.eid + 3), ax, ay, az
	for seg = 0, segments do
		local t = seg / segments
		local o = 1 - t
		local px = ax * o * o + cx * 2 * t * o + bx * t * t
		local py = ay * o * o + cy * 2 * t * o + by * t * t
		local pz = az * o * o + cz * 2 * t * o + bz * t * t
		local tx = (cx - ax) * 2 * o + (bx - cx) * 2 * t
		local ty = (cy - ay) * 2 * o + (by - cy) * 2 * t
		local tz = (cz - az) * 2 * o + (bz - cz) * 2 * t
		local tl = math.sqrt(tx * tx + ty * ty + tz * tz)
		if tl < 1e-6 then tx, ty, tz, tl = 1, 0, 0, 1 end
		tx, ty, tz = tx / tl, ty / tl, tz / tl

		local vx, vy, vz = na.x * o + nb.x * t, na.y * o + nb.y * t, na.z * o + nb.z * t
		local d = vx * tx + vy * ty + vz * tz
		vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
		local vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		if vl < 1e-6 then
			if math.abs(tz) < 0.9 then vx, vy, vz = 0, 0, 1 else vx, vy, vz = 1, 0, 0 end
			d = vx * tx + vy * ty + vz * tz
			vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
			vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		end
		vx, vy, vz = vx / vl, vy / vl, vz / vl
		local wx, wy, wz = ty * vz - tz * vy, tz * vx - tx * vz, tx * vy - ty * vx

		local ring = seg % 2 + 1
		v = v + math.sqrt((px - lx) ^ 2 + (py - ly) ^ 2 + (pz - lz) ^ 2) * vScale
		lx, ly, lz = px, py, pz
		rv[ring] = v
		Ring(ring, px, py, pz, vx, vy, vz, wx, wy, wz, ra * o + rb * t, la * o + lb * t, tr, sides, cr, cg, cb)
		if seg > 0 then Quads(3 - ring, ring, sides) end
	end
end

-- A tube through any list of points, for shapes that aren't mat strands.
local function Polyline(pts, radii, up, sides, cr, cg, cb, light)
	local tr = Trig(sides)
	local n = #pts
	local rsum = 0
	for i = 1, n do rsum = rsum + radii[i] end
	local vScale = 1 / (2 * math.pi * math.max(0.25, rsum / n) * TEX_STRETCH)
	local v = 0
	for i = 1, n do
		local p, q = pts[math.max(1, i - 1)], pts[math.min(n, i + 1)]
		local tx, ty, tz = q.x - p.x, q.y - p.y, q.z - p.z
		local tl = math.sqrt(tx * tx + ty * ty + tz * tz)
		if tl < 1e-6 then tx, ty, tz, tl = 1, 0, 0, 1 end
		tx, ty, tz = tx / tl, ty / tl, tz / tl

		local vx, vy, vz = up.x, up.y, up.z
		local d = vx * tx + vy * ty + vz * tz
		vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
		local vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		if vl < 1e-6 then
			if math.abs(tz) < 0.9 then vx, vy, vz = 0, 0, 1 else vx, vy, vz = 1, 0, 0 end
			d = vx * tx + vy * ty + vz * tz
			vx, vy, vz = vx - tx * d, vy - ty * d, vz - tz * d
			vl = math.sqrt(vx * vx + vy * vy + vz * vz)
		end
		vx, vy, vz = vx / vl, vy / vl, vz / vl
		local wx, wy, wz = ty * vz - tz * vy, tz * vx - tx * vz, tx * vy - ty * vx

		local pt = pts[i]
		local ring = i % 2 + 1
		if i > 1 then v = v + pt:Distance(pts[i - 1]) * vScale end
		rv[ring] = v
		Ring(ring, pt.x, pt.y, pt.z, vx, vy, vz, wx, wy, wz, radii[i], light, tr, sides, cr, cg, cb)
		if i > 1 then Quads(3 - ring, ring, sides) end
	end
end

EvilFungus.Strands = {
	Polyline = Polyline, Light = Light, MAT = MAT, FLESH = FLESH, DENSE = DENSE,
	ROOT = ROOT, VEIN = VEIN, BODY_THIN = BODY_THIN, BODY_THICK = BODY_THICK,
	DENSE_TINT = DENSE_TINT,
}

local function LevelRadius(level)
	return Lerp(level / LEVELS, R_THIN, R_THICK)
end

local function Radius(e)
	return LevelRadius(e.level)
end

-- A mat strand's colour before lighting, tinted for the stone skin when it wears one.
local function StrandColour(e, tint)
	local k = e.level / LEVELS
	local jitter = 0.9 + 0.2 * Hash(e.eid + 7)
	local tr, tg, tb = 1, 1, 1
	if tint then tr, tg, tb = tint[1], tint[2], tint[3] end
	return Lerp(k, ROOT[1], VEIN[1]) * jitter * tr,
		Lerp(k, ROOT[2], VEIN[2]) * jitter * tg,
		Lerp(k, ROOT[3], VEIN[3]) * jitter * tb
end

-- A strand as a thin tube.
local function Veiny(e, tint)
	local r = Radius(e)
	local cr, cg, cb = StrandColour(e, tint)
	Tube(e, r, r * TAPER, ROOT_SIDES, cr, cg, cb, nil, true)
end

-- A tube's faces averaged, so ribbons aren't brighter than the tubes they stand in for.
local RIBBON_SHADE = (1 + SHADE_LOW) * 0.5
local ribbonAt = Vector()

local function RibbonVert(x, y, z, normal, u, v, r, g, b)
	ribbonAt:SetUnpacked(x, y, z)
	Position(ribbonAt)
	Normal(normal)
	TexCoord(0, u, v)
	Colour(r, g, b, 255)
	Advance()
end

-- A strand as one flat quad along the surface, a third of a tube's quads. Straight, since from where ribbons
-- are drawn a strand's bow is under a pixel. Always lays its quad, even when degenerate, since the mesh was
-- begun for an exact count.
local function Ribbon(e, tint)
	local a, b = e.a, e.b
	local na, nb = a.normal, b.normal
	local ra = Radius(e)
	local rb = ra * TAPER
	local liftA, liftB = ra * LIFT + RIBBON_LIFT, rb * LIFT + RIBBON_LIFT
	local ax, ay, az = a.pos.x + na.x * liftA, a.pos.y + na.y * liftA, a.pos.z + na.z * liftA
	local bx, by, bz = b.pos.x + nb.x * liftB, b.pos.y + nb.y * liftB, b.pos.z + nb.z * liftB

	-- Across the strand, flat along the surface both ends sit on.
	local dx, dy, dz = bx - ax, by - ay, bz - az
	local ux2, uy2, uz2 = na.x + nb.x, na.y + nb.y, na.z + nb.z
	local sx, sy, sz = dy * uz2 - dz * uy2, dz * ux2 - dx * uz2, dx * uy2 - dy * ux2
	local sl = math.sqrt(sx * sx + sy * sy + sz * sz)
	if sl > 1e-6 then sx, sy, sz = sx / sl, sy / sl, sz / sl else sx, sy, sz = 1, 0, 0 end

	local cr, cg, cb = StrandColour(e, tint)
	local la, lb = Light(a) * RIBBON_SHADE, Light(b) * RIBBON_SHADE
	local va = Hash(e.eid + 3)
	local vb = va + math.sqrt(dx * dx + dy * dy + dz * dz) / (math.pi * (ra + rb) * TEX_STRETCH)
	local ar, ag, ab = math.min(255, cr * la), math.min(255, cg * la), math.min(255, cb * la)
	local br, bg, bb = math.min(255, cr * lb), math.min(255, cg * lb), math.min(255, cb * lb)
	RibbonVert(ax - sx * ra, ay - sy * ra, az - sz * ra, na, 0, va, ar, ag, ab)
	RibbonVert(ax + sx * ra, ay + sy * ra, az + sz * ra, na, 1, va, ar, ag, ab)
	RibbonVert(bx + sx * rb, by + sy * rb, bz + sz * rb, nb, 1, vb, br, bg, bb)
	RibbonVert(bx - sx * rb, by - sy * rb, bz - sz * rb, nb, 0, vb, br, bg, bb)
end

--[[ What the camera sees ]]

-- Copied out of Evil.GetScreen into upvalues. Vector calls per chunk per frame add up,
-- and a loop of nothing but arithmetic stays fast.
-- Everything is judged in pixels, not units, so zooming in just stretches every limit out with it.
local ex, ey, ez = 0, 0, 0
local fx, fy, fz, rx, ry, rz, ux, uy, uz = 1, 0, 0, 0, 1, 0, 0, 0, 1
local tanH, tanV, secH, secV = 1, 0.75, 1.414, 1.25
-- pxPerUnit is how many pixels a unit is across at a depth of one unit.
-- depthPerWidth is how deep a unit of width goes before it's thinner than the pixel limit. Shrinks with Evil.Quality
local pxPerUnit, depthPerWidth = 720, 1440
-- False for views that aren't the player's own, which get a flat range and no culling.
local framed = false
-- The depth past which a strand of each level is thinner than the pixel limit.
local levelDepth = {}

-- How deep something width units across can go before it's thinner than the pixel limit.
-- Every cutoff goes through here, so they all stop at the same MAX_RANGE.
local function SeenUntil(width)
	return math.min(MAX_RANGE, width * depthPerWidth)
end

local function Use()
	local s = Evil.GetScreen()
	ex, ey, ez = s.x, s.y, s.z
	fx, fy, fz, rx, ry, rz, ux, uy, uz = s.fx, s.fy, s.fz, s.rx, s.ry, s.rz, s.ux, s.uy, s.uz
	tanH, tanV, secH, secV, pxPerUnit = s.tanH, s.tanV, s.secH, s.secV, s.pxPerUnit
	depthPerWidth = pxPerUnit * Evil.Quality() / math.max(0.05, cv_pixels:GetFloat())
	for level = 0, LEVELS do levelDepth[level] = SeenUntil(2 * LevelRadius(level)) end
	framed = cv_cull:GetBool()
end

local function Legacy()
	ex, ey, ez = EyePos():Unpack()
	framed = false
end

-- How deep a sphere is along the view if any of it is on screen, nil if none is.
-- Without a known view it's 0 for anything inside the flat range.
local function Depth(cx, cy, cz, radius)
	local dx, dy, dz = cx - ex, cy - ey, cz - ez
	if not framed then
		local reach = LEGACY_RANGE + radius
		if dx * dx + dy * dy + dz * dz < reach * reach then return 0 end
		return nil
	end
	local z = fx * dx + fy * dy + fz * dz
	if z < -radius then return nil end
	local x = rx * dx + ry * dy + rz * dz
	if math.abs(x) - z * tanH > radius * secH then return nil end
	local y = ux * dx + uy * dy + uz * dz
	if math.abs(y) - z * tanV > radius * secV then return nil end
	return z
end

local function Web(node)
	local web = node.sheet
	if web then return web end
	local n = node.normal
	local ang = n:Angle()
	local spin = Hash(node.nid * 7) * math.pi * 2
	local c, s = math.cos(spin), math.sin(spin)
	local r0, u0 = ang:Right(), ang:Up()
	local right, up = r0 * c + u0 * s, u0 * c - r0 * s
	local half = Lerp(math.min(1, (node.folded or WEB_FULL) / WEB_FULL), WEB_HALF * 0.5, WEB_HALF)
	local variant = node.nid % WEB_VARIANTS
	local ou, ov = (variant % 2) * 0.5, math.floor(variant / 2) * 0.5
	local pts, quads = {}, 0
	for i = 0, WEB_GRID do
		pts[i] = {}
		for j = 0, WEB_GRID do
			local su, sv = i / WEB_GRID, j / WEB_GRID
			local start = node.pos + n * WEB_REACH + (right * (su * 2 - 1) + up * (sv * 2 - 1)) * half
			local tr = util.TraceLine({ start = start, endpos = start - n * WEB_REACH * 2.5, mask = MASK_SOLID_BRUSHONLY })
			if tr.Hit and not tr.StartSolid and not tr.HitSky and tr.HitNormal:Dot(n) > WEB_FACING then
				local lit = render.ComputeLighting(tr.HitPos + tr.HitNormal * 3, tr.HitNormal)
				local l = math.min(1.5, 0.1 + math.sqrt((lit.x + lit.y + lit.z) / 3) * 1.25)
				pts[i][j] = {
					pos = tr.HitPos + tr.HitNormal * WEB_LIFT, normal = tr.HitNormal,
					u = ou + WEB_INSET + su * (0.5 - WEB_INSET * 2), v = ov + WEB_INSET + sv * (0.5 - WEB_INSET * 2),
					r = math.min(255, ROOT[1] * l), g = math.min(255, ROOT[2] * l), b = math.min(255, ROOT[3] * l),
				}
			end
		end
	end
	for i = 0, WEB_GRID - 1 do
		for j = 0, WEB_GRID - 1 do
			if pts[i][j] and pts[i + 1][j] and pts[i + 1][j + 1] and pts[i][j + 1] then quads = quads + 1 end
		end
	end
	web = { pts = pts, quads = quads }
	node.sheet = web
	return web
end

local function WebVert(p)
	Position(p.pos)
	Normal(p.normal)
	TexCoord(0, p.u, p.v)
	Colour(p.r, p.g, p.b, 255)
	Advance()
end

local function Lay(web)
	local pts = web.pts
	for i = 0, WEB_GRID - 1 do
		for j = 0, WEB_GRID - 1 do
			local a, b, c, d = pts[i][j], pts[i + 1][j], pts[i + 1][j + 1], pts[i][j + 1]
			if a and b and c and d then
				WebVert(a)
				WebVert(b)
				WebVert(c)
				WebVert(d)
			end
		end
	end
end

-- One mesh for one skin: the strands are split by which skin they wear and each list is built the same
-- way. A draw call that fails partway still leaves the mesh, so the rest of the chunk keeps showing.
local function BuildMesh(quads, material, label, build)
	if quads <= 0 then return nil end
	local im = Mesh(material)
	mesh.Begin(im, MATERIAL_QUADS, quads)
	local ok, err = pcall(build)
	mesh.End()
	if not ok then ErrorNoHalt("Evil Fungus couldn't build " .. label .. ": ", err, "\n") end
	return im
end

-- The strands to draw. The thin ones inside settled mat stay hidden.
-- dense picks only the strands wearing the stone skin, or only the ones that aren't when false.
local function Collect(edges, perEdge, list, quads, dense)
	for e in pairs(edges) do
		if #list >= MAX_CHUNK_EDGES or quads + perEdge > MAX_CHUNK_QUADS then break end
		if (e.a.dense or e.b.dense or false) == dense
			and (not (e.a.felt or e.b.felt) or e.level >= VEIN_SHOWN) then
			list[#list + 1] = e
			quads = quads + perEdge
		end
	end
	return quads
end

local function Build(chunk)
	if chunk.mesh then
		chunk.mesh:Destroy()
		chunk.mesh = nil
	end
	if chunk.denseMesh then
		chunk.denseMesh:Destroy()
		chunk.denseMesh = nil
	end
	if chunk.webMesh then
		chunk.webMesh:Destroy()
		chunk.webMesh = nil
	end
	if chunk.count <= 0 then
		EvilFungus.Client.DropChunk(chunk)
		return
	end
	-- A chunk that lost strands keeps nothing built around them: its ribbons go with its tubes, so what draws
	-- here is always made from the strands still there.
	if chunk.invalid then
		if chunk.ribbons then chunk.ribbons:Destroy() end
		if chunk.denseRibbons then chunk.denseRibbons:Destroy() end
		chunk.ribbons, chunk.denseRibbons, chunk.invalid = nil, nil, nil
	end

	local webs, flat, shaped = {}, 0, 0
	for node in pairs(chunk.patches) do
		local web = node.sheet
		if not web and shaped < SHAPES_PER_BUILD then
			shaped = shaped + 1
			web = Web(node)
		elseif not web then
			chunk.due = RealTime()
		end
		if web and web.quads > 0 and flat + web.quads <= MAX_CHUNK_QUADS then
			webs[#webs + 1] = web
			flat = flat + web.quads
		end
	end
	chunk.webMesh = BuildMesh(flat, WEB, "a settled chunk", function()
		for _, web in ipairs(webs) do Lay(web) end
	end)
	-- The sheets the mesh was built from, so a cell can merge them into its own without re-tracing any of them.
	chunk.webSheets = webs

	local cell = chunk.cell
	if cell then
		cell.dirty, cell.webStale = true, true
	end

	local list, dense = {}, {}
	local quads = Collect(chunk.edges, SEGMENTS * ROOT_SIDES, list, 0, false)
	local denseQuads = Collect(chunk.edges, SEGMENTS * ROOT_SIDES, dense, 0, true)

	chunk.mesh = BuildMesh(quads, MAT, "a mat chunk", function()
		for _, e in ipairs(list) do Veiny(e) end
	end)

	chunk.denseMesh = BuildMesh(denseQuads, DENSE, "a dense chunk", function()
		for _, e in ipairs(dense) do Veiny(e, DENSE_TINT) end
	end)
end

--[[ Ribbons ]]

-- Ribbons are built straight from the strands, never from a chunk's tubes, so a chunk too far off to have
-- tubes still has ribbons. They're only built once something wants to draw them, and only so long a pass.
-- Until then, whatever's already built is drawn.
-- BuildMesh gives nil for a skin with no strands, kept as false so "built, empty" isn't rebuilt every frame.

-- Seconds of building left this pass. Only the builds spend it, so the ones called last in a pass, after all
-- the drawing, get the same chance as the first.
local lazyLeft = 0
local invalidLeft = 0

-- build, called only while this pass has building time left, and charged for what it takes.
local function Lazy(build)
	return function(thing)
		if lazyLeft <= 0 then return end
		local started = SysTime()
		build(thing)
		lazyLeft = lazyLeft - (SysTime() - started)
	end
end

-- Both skins' ribbons for the strands collected, plain then dense.
local function BuildRibbons(list, dense, what)
	return BuildMesh(#list, MAT, what, function()
		for _, e in ipairs(list) do Ribbon(e) end
	end) or false, BuildMesh(#dense, DENSE, what, function()
		for _, e in ipairs(dense) do Ribbon(e, DENSE_TINT) end
	end) or false
end

local ChunkRibbons = Lazy(function(chunk)
	local list, dense = {}, {}
	Collect(chunk.edges, 1, list, 0, false)
	Collect(chunk.edges, 1, dense, 0, true)
	if chunk.ribbons then chunk.ribbons:Destroy() end
	if chunk.denseRibbons then chunk.denseRibbons:Destroy() end
	chunk.ribbons, chunk.denseRibbons = BuildRibbons(list, dense, "a chunk's ribbons")
	chunk.ribbonsStale = false
end)

local function CellList(cell)
	if cell.dirty then
		local list, webs = {}, {}
		for chunk in pairs(cell.chunks) do
			list[#list + 1] = chunk
			if chunk.webMesh then webs[#webs + 1] = chunk end
		end
		cell.list, cell.webs, cell.dirty = list, webs, false
	end
	return cell.list
end

-- Every chunk's ribbons in a cell as one mesh, purely to save draw calls: it looks the same as the chunks' own.
-- A cell with more strands than one build can take without a hitch isn't merged, and its chunks go on drawing theirs.
local CellRibbons = Lazy(function(cell)
	cell.ribbonsAt, cell.ribbonsStale = RealTime(), false
	local list, dense, quads, denseQuads = {}, {}, 0, 0
	for _, chunk in ipairs(CellList(cell)) do
		quads = Collect(chunk.edges, 1, list, quads, false)
		denseQuads = Collect(chunk.edges, 1, dense, denseQuads, true)
	end
	if cell.ribbons then cell.ribbons:Destroy() end
	if cell.denseRibbons then cell.denseRibbons:Destroy() end
	cell.unmerged = #list >= MAX_CHUNK_EDGES or #dense >= MAX_CHUNK_EDGES or nil
	if cell.unmerged then
		cell.ribbons, cell.denseRibbons = false, false
		cell.ribInval = nil
		return
	end
	cell.ribbons, cell.denseRibbons = BuildRibbons(list, dense, "a cell's ribbons")
	cell.ribInval = nil
end)

-- A cell's stain, see STAIN_GRID. Each square lies on the average spot and surface of the strands in it, and is
-- tinted like them. Settled mat already draws its own webs, so its strands are left out.
local CellStain = Lazy(function(cell)
	cell.stainAt, cell.stainStale = RealTime(), false
	local bins, order = {}, {}
	for _, chunk in ipairs(CellList(cell)) do
		for e in pairs(chunk.edges) do
			local a, b = e.a, e.b
			if not (a.felt or b.felt) then
				local x, y, z = (a.x + b.x) * 0.5, (a.y + b.y) * 0.5, (a.z + b.z) * 0.5
				local key = math.floor(x / STAIN_GRID) % 1024 * 1048576 + math.floor(y / STAIN_GRID) % 1024 * 1024 + math.floor(z / STAIN_GRID) % 1024
				local bin = bins[key]
				if not bin then
					bin = { key = key, node = a, n = 0, level = 0, x = 0, y = 0, z = 0, nx = 0, ny = 0, nz = 0 }
					bins[key] = bin
					order[#order + 1] = bin
				end
				local na, nb = a.normal, b.normal
				bin.n, bin.level = bin.n + 1, bin.level + e.level
				bin.x, bin.y, bin.z = bin.x + x, bin.y + y, bin.z + z
				bin.nx, bin.ny, bin.nz = bin.nx + na.x + nb.x, bin.ny + na.y + nb.y, bin.nz + na.z + nb.z
			end
		end
	end
	for i = #order, MAX_CHUNK_QUADS + 1, -1 do order[i] = nil end

	-- Where the strands actually are, for the occlusion test. A cell's own middle can be underground or in the air.
	if #order > 0 then
		local mx, my, mz = 0, 0, 0
		for _, bin in ipairs(order) do mx, my, mz = mx + bin.x / bin.n, my + bin.y / bin.n, mz + bin.z / bin.n end
		mx, my, mz = mx / #order, my / #order, mz / #order
		local reach = 0
		for _, bin in ipairs(order) do
			local dx, dy, dz = bin.x / bin.n - mx, bin.y / bin.n - my, bin.z / bin.n - mz
			reach = math.max(reach, dx * dx + dy * dy + dz * dz)
		end
		cell.mid, cell.reach = Vector(mx, my, mz + STAIN_GRID), math.sqrt(reach) + STAIN_GRID
	end

	if cell.stain then cell.stain:Destroy() end
	local half = STAIN_GRID * 0.5
	cell.stain = BuildMesh(#order, STAIN, "a cell's stain", function()
		for _, bin in ipairs(order) do
			local normal = Vector(bin.nx, bin.ny, bin.nz)
			if normal:LengthSqr() < 1e-6 then normal:SetUnpacked(0, 0, 1) end
			normal:Normalize()
			local cx = bin.x / bin.n + normal.x * STAIN_LIFT
			local cy = bin.y / bin.n + normal.y * STAIN_LIFT
			local cz = bin.z / bin.n + normal.z * STAIN_LIFT

			-- Turned and textured a little differently per square, so the stain doesn't tile.
			local ang = normal:Angle()
			local spin = Hash(bin.key) * math.pi * 2
			local c, s = math.cos(spin), math.sin(spin)
			local r0, u0 = ang:Right(), ang:Up()
			local rx, ry, rz = (r0.x * c + u0.x * s) * half, (r0.y * c + u0.y * s) * half, (r0.z * c + u0.z * s) * half
			local ux2, uy2, uz2 = (u0.x * c - r0.x * s) * half, (u0.y * c - r0.y * s) * half, (u0.z * c - r0.z * s) * half
			local variant = bin.key % WEB_VARIANTS
			local u1, v1 = (variant % 2) * 0.5 + WEB_INSET, math.floor(variant / 2) * 0.5 + WEB_INSET
			local u2, v2 = u1 + 0.5 - WEB_INSET * 2, v1 + 0.5 - WEB_INSET * 2

			local k = bin.level / bin.n / LEVELS
			local light = Light(bin.node) * STAIN_SHADE
			local r = math.min(255, Lerp(k, ROOT[1], VEIN[1]) * light)
			local g = math.min(255, Lerp(k, ROOT[2], VEIN[2]) * light)
			local bl = math.min(255, Lerp(k, ROOT[3], VEIN[3]) * light)
			RibbonVert(cx - rx - ux2, cy - ry - uy2, cz - rz - uz2, normal, u1, v1, r, g, bl)
			RibbonVert(cx + rx - ux2, cy + ry - uy2, cz + rz - uz2, normal, u2, v1, r, g, bl)
			RibbonVert(cx + rx + ux2, cy + ry + uy2, cz + rz + uz2, normal, u2, v2, r, g, bl)
			RibbonVert(cx - rx + ux2, cy - ry + uy2, cz - rz + uz2, normal, u1, v2, r, g, bl)
		end
	end) or false
	cell.stainInval = nil
end)

-- One merged mesh of every web sheet in a cell, drawn instead of a mesh per settled chunk once the sheets are
-- too small on screen to tell apart. Same quads as the chunk meshes, so nothing looks different.
local LazyWeb = Lazy(function(cell)
	local list, quads, waiting = {}, 0, false
	for _, chunk in ipairs(CellList(cell)) do
		-- A chunk that lost strands still holds their sheets, so the merge leaves it out and asks again once it
		-- has been rebuilt.
		if chunk.invalid then
			waiting = true
		else
			local sheets = chunk.webSheets
			if sheets then
				for _, web in ipairs(sheets) do
					if quads + web.quads > MAX_CHUNK_QUADS then break end
					list[#list + 1] = web
					quads = quads + web.quads
				end
			end
		end
	end
	if cell.farWeb then cell.farWeb:Destroy() end
	cell.farWeb = BuildMesh(quads, WEB, "a far settled cell", function()
		for _, web in ipairs(list) do Lay(web) end
	end) or false
	cell.webStale, cell.webInval = waiting, nil
end)

-- Tubes are only rebuilt for chunks near enough to draw them. Further off a chunk draws ribbons, which keep
-- themselves up to date. Settled mat has webs, which show from much further.
local function Worth(chunk)
	if not framed or chunk.count <= 0 then return true end
	local dx, dy, dz = chunk.cx - ex, chunk.cy - ey, chunk.cz - ez
	local reach = next(chunk.patches) and MAX_RANGE or levelDepth[RIBBON_LEVEL - 1] * (1 + LOD_SLACK)
	return math.sqrt(dx * dx + dy * dy + dz * dz) - chunk.R <= reach
end

-- Only so long a frame goes on rebuilding the mat. Whatever's left waits for the next one.
local function Rebuild()
	local M = EvilFungus.Client
	local now, stop = RealTime(), SysTime() + BUILD_MS / 1000
	for chunk in pairs(M.due) do
		if not chunk.due then
			M.due[chunk] = nil
		elseif now >= chunk.due and Worth(chunk) then
			chunk.due = nil
			Build(chunk)
			if not chunk.due then M.due[chunk] = nil end
			if SysTime() >= stop then return end
		end
	end
end

local pass = {}
local candidates = {}
local cells, cellCount = {}, 0

local function BodyEdge(e, ra, rb, sides, segments, tint)
	local k = math.Clamp((e.a.shown + e.b.shown) / 8, 0, 1)
	local tr, tg, tb = 1, 1, 1
	if tint then tr, tg, tb = tint[1], tint[2], tint[3] end
	Tube(e, ra, rb, sides,
		Lerp(k, BODY_THIN[1], BODY_THICK[1]) * tr, Lerp(k, BODY_THIN[2], BODY_THICK[2]) * tg,
		Lerp(k, BODY_THIN[3], BODY_THICK[3]) * tb, segments)
end

-- How far a strand bows away from straight at its middle.
local function Bow(e)
	local bow = e.bow
	if bow then return bow end
	local a, b = e.a, e.b
	local len = a.pos:Distance(b.pos)
	bow = 0.5 * ((1 - a.normal:Dot(b.normal)) * len * BEND + math.abs(Hash(e.eid) - 0.5) * 2 * WIGGLE * len)
	e.bow = bow
	return bow
end

local function Pick(node, M)
	local b1, b2, b3, s1, s2, s3 = nil, nil, nil, -1, -1, -1
	for _, e in ipairs(node.edges) do
		local other = e.a == node and e.b or e.a
		local score = (M.body[other] and other.shown or 0) + e.level * 0.05
		if score > s1 then
			b3, s3, b2, s2, b1, s1 = b2, s2, b1, s1, e, score
		elseif score > s2 then
			b3, s3, b2, s2 = b2, s2, e, score
		elseif score > s3 then
			b3, s3 = e, score
		end
	end
	return b1, b2, b3
end

-- The body's strands are kept in small cells of their own, so no one rebuild is ever very big.
local function CellFor(e, M)
	local cell = e.bodyCell
	if cell then return cell end
	local a, b = e.a.pos, e.b.pos
	local ix = math.floor((a.x + b.x) * 0.5 / BODY_CELL)
	local iy = math.floor((a.y + b.y) * 0.5 / BODY_CELL)
	local iz = math.floor((a.z + b.z) * 0.5 / BODY_CELL)
	local key = (ix + 512) * 1048576 + (iy + 512) * 1024 + (iz + 512)
	cell = M.bodyCells[key]
	if not cell then
		cell = { list = {}, n = 0, cx = (ix + 0.5) * BODY_CELL, cy = (iy + 0.5) * BODY_CELL, cz = (iz + 0.5) * BODY_CELL }
		M.bodyCells[key] = cell
	end
	e.bodyCell = cell
	return cell
end

local function Queue(e, M)
	if not e or e.pass == pass then return 0 end
	e.pass = pass
	local cell = CellFor(e, M)
	if cell.pass ~= pass then
		cell.pass = pass
		cell.n = 0
	end
	cell.n = cell.n + 1
	cell.list[cell.n] = e
	return 1
end

local function ForgetBody(cell)
	if cell.bodyMesh then
		cell.bodyMesh:Destroy()
		cell.bodyMesh = nil
	end
	if cell.bodyDenseMesh then
		cell.bodyDenseMesh:Destroy()
		cell.bodyDenseMesh = nil
	end
	cell.bodyBuilt = nil
end

local bodyRa, bodyRb, bodySegments = {}, {}, {}

local function BakeBody(cell)
	ForgetBody(cell)
	cell.bodyBuilt = RealTime()
	local list, n = cell.list, cell.n
	for i = #list, n + 1, -1 do list[i] = nil end
	if n == 0 then return end

	-- A strand whose bow would be lost inside its own thickness is drawn straight.
	local sides, most = cell.lod.sides, cell.lod.segments
	local t = RealTime() * PULSE_RATE * EvilFungus.Setting("pulse_speed")
	local quads, denseQuads = 0, 0
	for i = 1, n do
		local e = list[i]
		local a, b = e.a, e.b
		local base = Radius(e)
		local ra = base + BODY_R * math.sqrt(a.shown) * (1 + PULSE * math.sin(t + a.nid * PULSE_SPREAD))
		local rb = base + BODY_R * math.sqrt(b.shown) * (1 + PULSE * math.sin(t + b.nid * PULSE_SPREAD))
		local segments = most > 1 and Bow(e) < STRAIGHT * math.min(ra, rb) and 1 or most
		bodyRa[i], bodyRb[i], bodySegments[i] = ra, rb, segments
		if a.dense or b.dense then
			denseQuads = denseQuads + sides * segments
		else
			quads = quads + sides * segments
		end
	end

	cell.bodyMesh = BuildMesh(quads, FLESH, "its body", function()
		for i = 1, n do
			local e = list[i]
			if not (e.a.dense or e.b.dense) then BodyEdge(e, bodyRa[i], bodyRb[i], sides, bodySegments[i]) end
		end
	end)

	cell.bodyDenseMesh = BuildMesh(denseQuads, DENSE, "its dense body", function()
		for i = 1, n do
			local e = list[i]
			if e.a.dense or e.b.dense then
				BodyEdge(e, bodyRa[i], bodyRb[i], sides, bodySegments[i], DENSE_TINT)
			end
		end
	end)
end

-- Which strands are body worth drawing, and where. What the server says about the body only changes a few times a second.
-- This doesn't look at where the camera is facing, so a quick turn finds the body already waiting.
local function Select(M)
	local range = framed and SeenUntil(2 * BODY_NOM) or LEGACY_RANGE
	local r2, n = range * range, 0
	for node in pairs(M.body) do
		if node.shown > BODY_GONE then
			local dx, dy, dz = node.x - ex, node.y - ey, node.z - ez
			local d2 = dx * dx + dy * dy + dz * dz
			if d2 < r2 then
				n = n + 1
				candidates[n] = node
				node.d2 = d2
			end
		end
	end
	for i = #candidates, n + 1, -1 do candidates[i] = nil end
	if n > BODY_NODES then
		table.sort(candidates, function(a, b) return a.d2 < b.d2 end)
		for i = n, BODY_NODES + 1, -1 do candidates[i] = nil end
		n = BODY_NODES
	end

	pass = {}
	local queued = 0
	for i = 1, n do
		local e1, e2, e3 = Pick(candidates[i], M)
		queued = queued + Queue(e1, M) + Queue(e2, M) + Queue(e3, M)
	end
	M.bodyDrawn = queued

	local now, count = RealTime(), 0
	for _, cell in pairs(M.bodyCells) do
		if cell.pass == pass then
			count = count + 1
			cells[count] = cell
			cell.seen = now
			cell.lod = Evil.Band(cell, Evil.PixelsAt(cell.cx, cell.cy, cell.cz, 2 * BODY_NOM), BODY_LOD)
		elseif cell.bodyMesh and now - (cell.seen or 0) > BODY_KEEP then
			ForgetBody(cell)
		end
	end
	for i = cellCount, count + 1, -1 do cells[i] = nil end
	cellCount = count
	table.sort(cells, function(a, b) return (a.bodyBuilt or -1) < (b.bodyBuilt or -1) end)
end

-- Meshes drawn this frame by kind, for the stats readout. dense counts every stone skin mesh, whatever its kind.
local tally = { frame = -1, tubes = 0, ribbons = 0, cellRibbons = 0, stains = 0, webs = 0, webFar = 0, body = 0, dense = 0, cells = 0, hidden = 0, passes = 0, mainPasses = 0 }

-- Draws one mesh if there is one, and counts it under key for the cost readout.
local function Blit(im, key)
	if not im then return end
	tally[key] = tally[key] + 1
	im:Draw()
end

local nextPick, baked = 0, -1

-- The body is the only part that moves. Each cell is rebuilt to pulse every so often, nearer ones more often,
-- stalest first and only for so long a frame.
local function DrawBody(main)
	local M = EvilFungus.Client
	local frame = FrameNumber()
	if main and baked ~= frame then
		baked = frame
		local now = RealTime()
		if now >= nextPick then
			nextPick = now + BODY_PICK
			Select(M)
		end

		local stop = SysTime() + BODY_MS / 1000
		for i = 1, cellCount do
			local cell = cells[i]
			if now - (cell.bodyBuilt or -math.huge) >= cell.lod.pulse then
				BakeBody(cell)
				if SysTime() >= stop then break end
			end
		end
	end

	render.SetMaterial(FLESH)
	for i = 1, cellCount do
		local cell = cells[i]
		if Depth(cell.cx, cell.cy, cell.cz, BODY_CELL_R) then Blit(cell.bodyMesh, "body") end
	end
	render.SetMaterial(DENSE)
	for i = 1, cellCount do
		local cell = cells[i]
		if Depth(cell.cx, cell.cy, cell.cz, BODY_CELL_R) then Blit(cell.bodyDenseMesh, "dense") end
	end
end

--[[ Picking a chunk's mesh ]]

-- Which of a chunk's two meshes to draw. It has to go a little past the line to switch, so a slow zoom doesn't flicker.
local function Tier(chunk, z, line)
	local want = z > line and 1 or 0
	local was = chunk.tier or 0
	if want ~= was then
		local past = want > was and z / (1 + LOD_SLACK) or z * (1 + LOD_SLACK)
		if (past > line and 1 or 0) ~= want then want = was end
	end
	chunk.tier = want
	return want
end

-- Which mesh a chunk draws in this view, 0 for tubes and 1 for ribbons, nil when it's off screen.
local function Place(chunk, line)
	local cz = Depth(chunk.cx, chunk.cy, chunk.cz, chunk.R)
	if not cz then return nil end
	if not framed then return 0 end
	return Tier(chunk, cz, line)
end

-- How a cell's strands draw in this view, "chunks" or "ribbons" merged into one mesh. Merged ribbons are one draw
-- a cell, so they last as far as the view goes. A cell is judged by its nearest edge, so it never merges while any
-- part of it still needs more.
local function Mode(cell, z)
	if not framed then return "chunks" end
	if z - cell.R <= levelDepth[MERGE_LEVEL - 1] then return "chunks" end
	if cell.ribInval or cell.ribbons == nil or cell.ribbonsStale and RealTime() - cell.ribbonsAt >= RIBBON_EVERY then
		CellRibbons(cell)
	end
	-- A cell that lost strands draws its own chunks until the merged mesh is built again, so nothing shows a
	-- strand that has gone.
	if cell.ribbons == nil or cell.unmerged or cell.ribInval then return "chunks" end
	return "ribbons"
end

-- Whether a merged cell is hidden behind something, tested with a camera-facing square over its strands, see
-- OCCLUDE_BELOW. Between tests it keeps its last answer, so it's only as current as the last one.
local function Hidden(cell)
	if not cell.mid or Evil.Quality() >= OCCLUDE_BELOW then
		cell.probes = nil
		return false
	end
	local now = RealTime()
	if not cell.probes and now >= (cell.probeAt or 0) then cell.probes = OCCLUDE_FRAMES end
	if cell.probes then
		cell.pixvis = cell.pixvis or util.GetPixelVisibleHandle()
		local seen = util.PixelVisible(cell.mid, cell.reach, cell.pixvis)
		cell.probes = cell.probes - 1
		if cell.probes <= 0 then
			-- Staggered, so cells that came into view together aren't all tested on the same frame again.
			cell.probes, cell.probeAt, cell.occluded = nil, now + OCCLUDE_EVERY * (0.75 + 0.5 * math.random()), seen <= 0
		end
	end
	return cell.occluded == true
end

-- Draws one chunk's skin. Ribbons stand in for tubes that aren't built yet, and tubes for ribbons, so a chunk
-- shows whichever it has rather than nothing.
local function DrawChunk(chunk, tier, dense)
	-- A chunk that just lost strands is built before it draws: a mesh with a culled strand in it is never shown.
	if chunk.invalid then
		if invalidLeft <= 0 then return end
		local started = SysTime()
		Build(chunk)
		invalidLeft = invalidLeft - (SysTime() - started)
		if EvilFungus.Client.chunks[chunk.key] ~= chunk then return end
	end
	local tubes, ribbons
	if dense then tubes, ribbons = chunk.denseMesh, chunk.denseRibbons else tubes, ribbons = chunk.mesh, chunk.ribbons end
	-- Judged on both skins, or a chunk with tubes in only one would build ribbons for the other every time it grew.
	if tier == 0 and (chunk.mesh or chunk.denseMesh) then
		Blit(tubes, dense and "dense" or "tubes")
		return
	end
	if chunk.ribbons == nil or chunk.denseRibbons == nil or chunk.ribbonsStale then
		ChunkRibbons(chunk)
		if dense then ribbons = chunk.denseRibbons else ribbons = chunk.ribbons end
	end
	if ribbons == nil then
		Blit(tubes, dense and "dense" or "tubes")
	else
		Blit(ribbons, dense and "dense" or "ribbons")
	end
end

-- Draws one skin of a cell. The plain pass picks the cell's mode and places every chunk, and the dense pass
-- reuses both, so the dense pass must run straight after the plain one, over the same cells.
local function DrawCell(cell, z, dense)
	if not dense then
		cell.mode = Mode(cell, z)
		cell.hidden = cell.mode == "ribbons" and Hidden(cell)
		if cell.hidden then tally.hidden = tally.hidden + 1 end
	end
	if cell.hidden then return end
	local mode = cell.mode
	if mode == "ribbons" then
		if dense then Blit(cell.denseRibbons, "dense") else Blit(cell.ribbons, "cellRibbons") end
		return
	end

	local list = CellList(cell)
	local line = levelDepth[RIBBON_LEVEL - 1]
	for i = 1, #list do
		local chunk = list[i]
		if not dense then chunk.placed = Place(chunk, line) end
		if chunk.placed then DrawChunk(chunk, chunk.placed, dense) end
	end
end

local shownAt = -1

local function Show()
	local frame = FrameNumber()
	if shownAt == frame then return end
	shownAt = frame
	local M = EvilFungus.Client
	local k = math.min(1, FrameTime() * BODY_SHOW)
	for node in pairs(M.body) do
		node.shown = node.shown + (node.target - node.shown) * k
		if node.target <= 0 and node.shown < BODY_GONE then
			node.shown = 0
			M.body[node] = nil
		end
	end
end

hook.Add("Think", "EvilFungusRender", Show)

local IDENTITY = Matrix()

local function Clean()
	render.SetStencilEnable(false)
	render.SetScissorRect(0, 0, 0, 0, false)
	render.OverrideDepthEnable(false, false)
	render.OverrideColorWriteEnable(false, false)
	render.OverrideAlphaWriteEnable(false, false)
	render.OverrideBlend(false)
	render.MaterialOverride()
	render.CullMode(MATERIAL_CULLMODE_CCW)
	render.DepthRange(0, 1)
	render.SetBlend(1)
	render.SetColorModulation(1, 1, 1)
end

-- Water draws the scene again into its own targets, once reflected and once seen through the surface,
-- and strands are lost in its ripples, so neither is worth drawing the fungus twice for.
-- Glass mirrors reflect into the same target, but across an upright plane, so only a reflection straight
-- above or below the eye counts as water.
local function WaterView()
	local rt = render.GetRenderTarget()
	if not rt then return false end
	local target = string.lower(rt:GetName())
	if target == "_rt_waterrefraction" then return true end
	if target ~= "_rt_waterreflection" then return false end
	local s, o = Evil.GetScreen(), render.GetViewSetup().origin
	return math.abs(o.x - s.x) < 1 and math.abs(o.y - s.y) < 1
end

function EvilFungus.DrawPass(name, draw)
	local drawn
	local function Run(depth, sky, sky3d)
		if depth or sky3d or WaterView() then return end
		local main = Evil.MainView(depth, sky, sky3d)
		drawn = FrameNumber()
		Clean()
		local clip = not render.GetRenderTarget() and render.EnableClipping(false)
		cam.PushModelMatrix(IDENTITY)
		local ok, err = pcall(draw, main)
		cam.PopModelMatrix()
		if clip then render.EnableClipping(true) end
		if not ok then ErrorNoHalt("Evil Fungus couldn't draw: ", err, "\n") end
	end
	local function Late(depth, sky, sky3d)
		if drawn ~= FrameNumber() then Run(depth, sky, sky3d) end
	end
	local function Reset(depth, _, sky3d)
		if not depth and not sky3d then drawn = nil end
	end
	hook.Add("PreDrawOpaqueRenderables", name, Reset)
	hook.Add("PostDrawOpaqueRenderables", name, Run)
	hook.Add("PreDrawTranslucentRenderables", name, Late)
	hook.Add("PostDrawTranslucentRenderables", name, function(depth, sky, sky3d)
		Late(depth, sky, sky3d)
		Reset(depth, sky, sky3d)
	end)
end

-- The cells in view this pass and their depths. The debug overlay redraws them after the mat.
local vis, visZ, visCount = {}, {}, 0

--[[ LOD debug overlay ]]

local cv_lod = CreateClientConVar("evil_fungus_lod_debug", "0", false, false, "Debug: boxes every chunk in view by what it drew. Legend on screen")

local LOOKS = {
	tubes = Color(0, 255, 0),
	ribbons = Color(255, 230, 0),
	cellRibbons = Color(255, 140, 0),
	hidden = Color(0, 160, 255),
	noMesh = Color(128, 128, 128),
}
local boxAt, boxMin, boxMax, boxAngle = Vector(), Vector(), Vector(), Angle(0, 0, 0)

-- What a chunk drew in the last pass, the same way DrawChunk picks. nil for off screen, or settled patches
-- with nothing but webs.
local function Look(cell, chunk)
	if cell.hidden then return "hidden" end
	if cell.mode == "ribbons" then return "cellRibbons" end
	local tier = chunk.placed
	if not tier then return nil end
	local tubes, ribbons = chunk.mesh or chunk.denseMesh, chunk.ribbons or chunk.denseRibbons
	if tier == 0 and tubes then return "tubes" end
	if ribbons then return "ribbons" end
	if tubes then return "tubes" end
	if chunk.webMesh then return nil end
	return "noMesh"
end

local function DrawLodDebug()
	for i = 1, visCount do
		local cell = vis[i]
		for _, chunk in ipairs(CellList(cell)) do
			local look = Look(cell, chunk)
			if look then
				local h = chunk.size * 0.5
				boxAt:SetUnpacked(chunk.cx, chunk.cy, chunk.cz)
				boxMin:SetUnpacked(-h, -h, -h)
				boxMax:SetUnpacked(h, h, h)
				render.DrawWireframeBox(boxAt, boxAngle, boxMin, boxMax, LOOKS[look], true)
			end
		end
	end
end

hook.Add("HUDPaint", "EvilFungusLodDebug", function()
	if not cv_lod:GetBool() then return end
	-- Ribbons are judged by a chunk's middle, merging and gone by a cell's nearest edge, all as depth along the view.
	local lines = {
		("lod             quality %.2f, ribbons past %d, merged and stained past %d units deep"):format(
			Evil.Quality(), levelDepth[RIBBON_LEVEL - 1] or 0, levelDepth[MERGE_LEVEL - 1] or 0),
		"boxes           green tubes, yellow ribbons, orange cell's merged ribbons with its stain,",
		"                blue hidden behind something (only under the quality floor), grey no mesh (not built yet, or nothing showable)",
	}
	for i, line in ipairs(lines) do
		draw.SimpleText(line, "BudgetLabel", 24, 400 + i * 14, color_white)
	end
end)

local rebuilt = -1

EvilFungus.DrawPass("EvilFungusRender", function(main)
	local M = EvilFungus.Client
	if not M.cells then return end
	local t = SysTime()
	local frame = FrameNumber()
	if main then Use() else Legacy() end
	lazyLeft, invalidLeft = LAZY_MS / 1000, INVALID_MS / 1000
	if main and rebuilt ~= frame then
		rebuilt = frame
		Show()
		Rebuild()
		t = EvilFungus.Measure("fungus rebuild", t)
	end
	if tally.frame ~= frame then
		for key in pairs(tally) do tally[key] = 0 end
		tally.frame = frame
	end
	tally.passes = tally.passes + 1
	if main then tally.mainPasses = tally.mainPasses + 1 end
	render.SetMaterial(MAT)
	visCount = 0
	for _, cell in pairs(M.cells) do
		local z = Depth(cell.cx, cell.cy, cell.cz, cell.R)
		if z then
			visCount = visCount + 1
			vis[visCount] = cell
			visZ[visCount] = z
			DrawCell(cell, z, false)
		end
	end
	for i = #vis, visCount + 1, -1 do vis[i], visZ[i] = nil, nil end
	tally.cells = tally.cells + visCount

	render.SetMaterial(DENSE)
	for i = 1, visCount do
		DrawCell(vis[i], visZ[i], true)
	end

	-- Stains from the merge line out, under the ribbons, as far as the view goes: a stain is one cheap draw a cell. Only in the player's own view, mirrors and cameras draw every cell as chunks.
	if framed then
		render.SetMaterial(STAIN)
		local from = levelDepth[MERGE_LEVEL - 1]
		for i = 1, visCount do
			local cell = vis[i]
			if visZ[i] - cell.R > from and not cell.hidden then
				-- stainAt is only stamped once the cell has a stain.
				local stale = cell.stain and cell.stainStale and RealTime() - cell.stainAt >= RIBBON_EVERY
				if cell.stain == nil or stale or cell.stainInval then CellStain(cell) end
				if not cell.stainInval then Blit(cell.stain, "stains") end
			end
		end
	end

	render.SetMaterial(WEB)
	-- A sheet per chunk close up, one merged mesh per cell once a sheet is only a few pixels across, so a wide
	-- settled field costs one draw call a cell instead of one a chunk. Same quads either way.
	local nearWeb = framed and math.min(MAX_RANGE, 2 * WEB_HALF * pxPerUnit / WEB_MIN_PX) or 0
	for i = 1, visCount do
		local cell, z = vis[i], visZ[i]
		if not framed or z - cell.R <= nearWeb then
			local webs = cell.webs
			for j = 1, #webs do
				local chunk = webs[j]
				local im = chunk.webMesh
				if im then
					local cz = Depth(chunk.cx, chunk.cy, chunk.cz, chunk.R)
					if cz and (not framed or cz - chunk.R <= nearWeb) then Blit(im, "webs") end
				end
			end
		elseif z - cell.R <= MAX_RANGE then
			if cell.webStale or cell.farWeb == nil or cell.webInval then LazyWeb(cell) end
			if not cell.webInval then Blit(cell.farWeb, "webFar") end
		end
	end
	t = EvilFungus.Measure("fungus mat", t)
	DrawBody(main)
	EvilFungus.Measure("fungus body", t)
	if main and cv_lod:GetBool() then DrawLodDebug() end
end)

hook.Add("HUDPaint", "EvilFungusStats", function()
	if not cv_stats:GetBool() then return end
	local M = EvilFungus.Client
	local chunks, strands, patches, cellCountAll = 0, 0, 0, 0
	for _, chunk in pairs(M.chunks) do
		chunks = chunks + 1
		strands = strands + chunk.count
		for _ in pairs(chunk.patches or {}) do patches = patches + 1 end
	end
	for _ in pairs(M.cells or {}) do cellCountAll = cellCountAll + 1 end
	strands = strands - patches
	-- Below evil_cost's readout, so both fit on screen at once
	local lines = {
		("mat             %d chunks, %d strands, %d settled"):format(chunks, strands, patches),
		("body            %d strands"):format(M.bodyDrawn or 0),
		("meshes drawn    %d tubes, %d ribbons, %d cell ribbons, %d stains, %d web, %d web far, %d body, %d dense (any kind)"):format(tally.tubes, tally.ribbons, tally.cellRibbons, tally.stains, tally.webs, tally.webFar, tally.body, tally.dense),
		("cells in view   %d of %d, %d hidden behind something%s"):format(tally.cells, cellCountAll, tally.hidden, framed and "" or "  (no view culling)"),
		("draw passes     %d this frame, %d of them the player's own view"):format(tally.passes, tally.mainPasses),
		("synced          %d of %d nodes"):format(M.count or 0, GetGlobal2Int(EvilFungus.NODES_VAR, 0)),
	}
	for i, line in ipairs(lines) do
		draw.SimpleText(line, "BudgetLabel", 24, 300 + i * 14, color_white)
	end
end)
