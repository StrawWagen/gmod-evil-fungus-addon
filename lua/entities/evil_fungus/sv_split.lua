-- Broken-off pieces of a mat are still part of the colony that owns the graph, so their body sits in the big
-- mat's shadow: one goal pulls one lobe, and every piece is dragged along behind it. This walks the mat one
-- piece at a time. A walk covers everything joined to one strand; a walk that turns out to be a cut-off piece
-- with ten strands or more is lifted out and handed to a colony of its own, which then grows it as its own
-- network (see Mat:Carve and EvilFungus.Adopt). A smaller piece is left where it is, part of the mat it grew
-- on, rather than becoming one more colony to think about. A walk that reaches the colony's seed strand is
-- looking at the body itself, and nothing comes off it. When the seed is gone, a strand a lobe is pulled
-- through stands in for it -- or the largest piece on the mat -- so the network holding it keeps the colony
-- and the rest come off around it.
--
-- A walk only ever covers one piece, so the sweeps chain: when a walk ends, the next strand this sweep has not
-- walked yet starts a walk of its own, and so on until every strand on the mat has been looked at once. A walk
-- that runs into a strand the sweep already covered belongs to that piece rather than being one of its own, and
-- stops there, so a strand grown into the body since the sweep began costs almost nothing. When the whole mat is
-- covered the sweep ends. Only one sweep runs on the map at a time, picked at random by a shared ticker, and the
-- SPLIT_INTERVAL countdown to the next pick starts once the running sweep is done.
--
-- The walk creeps over the mat a few strands per tick instead of flooding it in one go, so a huge network never
-- spikes a frame, and the debug crosses trail behind the front the way the footstep waves do.
--
-- A walk moves whatever it covers: a patch's settled cell and a woven catch's count are carried across with the
-- strands, and a dead strand is skipped since it no longer belongs to either mat. A sleeper's nest stays on its
-- strand, so feeding follows the strand to whichever mat holds it now.

local SPLIT_INTERVAL = 2
-- A piece that comes off with fewer strands than this stays part of the mat it grew on: a colony of its own
-- would only cost frames, and none of its strands or the patches folded under them are worth losing.
local SPLIT_MIN_KEEP = 10
-- Strands walked per tick. Small enough that a massive colony spreads the work over many frames.
local SPLIT_BUDGET = 8
-- How long a walked strand stays drawn, so the lime crosses follow the front instead of filling the mat.
local TRAIL = 0.4
local TAKEN = Color(150, 255, 80)
local LIFT = 5
-- A walk that somehow never finishes is dropped rather than kept forever; what it covered still counts.
local STALE = 30

-- Drops everything the colony remembers about strands that now belong to another fungus, then re-settles so
-- its own body and centre are the part it kept.
function ENT:Forgot(set)
	if self.Goal and set[self.Goal] then self.Goal = nil end
	if self.PreyNode and set[self.PreyNode] then self.PreyNode = nil end
	if self.Tending and self.Tending.nest and set[self.Tending.nest] then self.Tending = nil end
	for ent, st in pairs(self.Touching) do
		if st.node and set[st.node] then self.Touching[ent] = nil end
	end
	for ent, t in pairs(self.Threads) do
		if t.node and set[t.node] then self.Threads[ent] = nil end
	end
	-- A ragdoll whose nest went with the piece is not this colony's to keep any more. Drop the claim so a colony
	-- removed before the sleeper checks again doesn't take the ragdoll with it; the piece's colony claims it.
	for rag in pairs(self.Claimed or {}) do
		local s = EvilFungus.Sleepers[rag]
		local w = EvilFungus.Sleep.wired[rag]
		local nest = s and s.nest or w and w.nest
		local holder = nest and EvilFungus.Mat.Holder(nest)
		if holder and set[holder] then
			self:Unclaim(rag)
			if w then w.fungus = nil end
		end
	end
	self.Parts, self.Bias = {}, {}
	self.Route, self.Plan, self.Waypoint = nil, nil, nil
	self.GoalStale = true
	self.NextDecide = 0
	self.BodySet, self.BodySetAt = nil, nil
	self.Dist = nil
	self:Settle()
end

-- The next strand this sweep has not walked yet, found by running the mat's id table forward from the last
-- start rather than scanning the whole mat for each piece, so a sweep costs one pass over the ids however many
-- pieces it holds. A dead strand can never carry a piece, so it is simply marked covered.
local function Unwalked(colony, sweep)
	local mat = colony.Mat
	local id = sweep.at
	while true do
		id = id + 1
		if id >= mat.nextId then return nil end
		sweep.at = id
		local node = mat.nodes[id]
		if node then
			if node.dead then
				sweep.done[node] = true
			elseif not sweep.done[node] then
				return node
			end
		end
	end
end

-- Ends a walk, remembering what it covered so the sweep moves on to the next piece.
local function Stop(colony, w)
	local sweep = w.sweep
	for node in pairs(w.seen) do sweep.done[node] = true end
	colony.Split = nil
end

-- The biggest joined piece on the mat: the body anchor when the old seed is gone and no lobe anchor is
-- left, so the largest network keeps the colony and smaller ones come off around it.
local function Largest(mat)
	local seen, best, bestCount = {}, nil, 0
	for id = 1, mat.nextId - 1 do
		local root = mat.nodes[id]
		if root and not root.dead and mat.nodes[root.id] == root and not seen[root] then
			local stack, count = { root }, 0
			seen[root] = true
			while #stack > 0 do
				local node = stack[#stack]
				stack[#stack] = nil
				count = count + 1
				for _, e in ipairs(node.edges) do
					local other = e.a == node and e.b or e.a
					if not other.dead and mat.nodes[other.id] == other and not seen[other] then
						seen[other] = true
						stack[#stack + 1] = other
					end
				end
			end
			if count > bestCount then best, bestCount = root, count end
		end
	end
	return best
end

-- Begins a fresh sweep of the colony's mat. The colony needs a seed strand first, since that is how a walk
-- tells the body from a piece.
function ENT:StartSweep(now)
	if self.Split or self.Sweep then return end
	if EvilFungus.Setting("fragments") <= 0 or not EvilFungus.ColonyRoom() then return end
	-- The colony's heart must be a strand this mat still holds. A burned or handed-over seed is replaced
	-- by any strand a lobe is pulled through, and failing that by the largest joined piece on the mat, so a
	-- broken network still has a body anchor and the pieces without it can come off.
	local mat = self.Mat
	if not self.Seed or self.Seed.dead or mat.nodes[self.Seed.id] ~= self.Seed then
		self.Seed = nil
		for node in pairs(self.LobeOf or {}) do
			if not node.dead and mat.nodes[node.id] == node then self.Seed = node break end
		end
		if not self.Seed then self.Seed = Largest(mat) end
	end
	if not self.Seed then return end
	self.Sweep = { done = {}, at = 0 }
end

-- Starts the next walk with the strand the sweep has not covered yet, carrying an active sweep from piece to
-- piece. The sweep itself is begun by the shared picker below.
function ENT:SplitScan(now)
	if EvilFungus.Setting("fragments") <= 0 then
		self.Sweep, self.Split = nil, nil
		return
	end
	if self.Split or not self.Sweep then return end
	if not EvilFungus.ColonyRoom() then return end
	local sweep = self.Sweep
	local pick = Unwalked(self, sweep)
	if not pick then
		self.Sweep = nil
		return
	end
	self.Split = {
		sweep = sweep, mat = self.Mat, seen = { [pick] = true }, stack = { pick },
		list = {}, stamp = {}, at = now,
	}
end

local ai_disabled = GetConVar("ai_disabled")

-- One colony starts a sweep at a time, picked at random, rather than every colony keeping a countdown of its
-- own, and the SPLIT_INTERVAL countdown only starts once the previous sweep has finished walking its mat: a
-- sweep lasts as long as its mat needs (a 12k mat walks for half a minute at SPLIT_BUDGET a tick), so
-- arming the next pick on a fixed clock let a sweep start on another colony every 2 s and the walks stack up
-- with the colony count, costing SPLIT_BUDGET strands a tick per sweeping colony. Now the map walks one
-- sweep at a time however many colonies it holds, and a colony is picked again every sweep-plus-interval.
local nextSplit = 0
local sweeping = false
hook.Add("Tick", "EvilFungusSplit", function()
	local now = CurTime()
	local active = false
	for colony in pairs(EvilFungus.Colonies) do
		if IsValid(colony) and (colony.Split or colony.Sweep) then active = true break end
	end
	if active then
		sweeping = true
		return
	end
	if sweeping then
		-- The last sweep is done: begin the interval now.
		sweeping = false
		nextSplit = now + SPLIT_INTERVAL
		return
	end
	if now < nextSplit then return end
	if EvilFungus.Setting("fragments") <= 0 then return end
	if ai_disabled and ai_disabled:GetBool() then return end
	local pick, n = nil, 0
	for colony in pairs(EvilFungus.Colonies) do
		if IsValid(colony) and not colony.Absorbed and not colony.Sweep then
			n = n + 1
			if math.random(n) == 1 then pick = colony end
		end
	end
	if pick then
		pick:StartSweep(now)
		nextSplit = now + SPLIT_INTERVAL
	end
end)

-- Takes a few strands off the walk each tick, then either carries on or settles the piece. Meeting a strand an
-- earlier walk already covered ends this one: it is part of that piece, so nothing here is cut off.
function ENT:SplitStep(now)
	local w = self.Split
	if not w then return end
	if now - w.at > STALE then Stop(self, w) return end
	local sweep = w.sweep
	local budget = SPLIT_BUDGET
	while budget > 0 do
		local node = w.stack[#w.stack]
		if not node then
			self:SplitDone(w)
			return
		end
		w.stack[#w.stack] = nil
		budget = budget - 1
		-- The mat settles, merges and loses strands while the walk spans ticks: a strand it reached can be
		-- asleep under a patch by the time it is taken off the stack, or cut away. A sleeper keeps its old
		-- edge list, which still names awake strands, so walking on from one would cross the graph through a
		-- strand that is no longer in it (and into the body it was cut from). Only a strand the mat holds
		-- awake right now is walked from.
		if not node.dead and w.mat.nodes[node.id] == node then
			w.list[#w.list + 1] = node
			w.stamp[node] = now
			-- The colony's seed: this network is the body, not a piece.
			if node == self.Seed then
				Stop(self, w)
				return
			end
			for _, e in ipairs(node.edges) do
				local other = e.a == node and e.b or e.a
				if not other.dead and not w.seen[other] then
					if sweep.done[other] then
						Stop(self, w)
						return
					end
					w.seen[other] = true
					w.stack[#w.stack + 1] = other
				end
			end
		end
	end
end

-- What the walk covered, as the mat holds it now: the live strands and patches joined to it, with every sleeper
-- and every strand cut away since the walk passed left out. The walk spans ticks and the mat settles, merges
-- and loses strands meanwhile: a strand covered early on can be asleep under a patch by the time the walk ends,
-- and a patch covered can be asleep in a run. Carving the set the walk saw would move a sleeper into the new
-- mat while it is still listed under a patch that stayed here; when that patch wakes it places the same strand
-- back into this mat too, so the strand is counted and simulated in two mats, and whichever removes it first
-- drops it from the client while the other goes on flowing body through it. Nil when the piece has grown back
-- onto the body, or is gone.
function ENT:Piece(w)
	local mat = w.mat
	if mat ~= self.Mat then return end
	local start
	for node in pairs(w.seen) do
		if not node.dead and mat.nodes[node.id] == node then start = node break end
	end
	if not start then return end

	local part, stack = { [start] = true }, { start }
	local n = 0
	while #stack > 0 do
		local node = stack[#stack]
		stack[#stack] = nil
		if node == self.Seed then return end
		n = n + 1
		for _, e in ipairs(node.edges) do
			local other = e.a == node and e.b or e.a
			if not part[other] and not other.dead and mat.nodes[other.id] == other then
				part[other] = true
				stack[#stack + 1] = other
			end
		end
	end
	if n < SPLIT_MIN_KEEP then return end
	return part
end

-- The walk is done: hand the piece off if it carries a colony's worth of strands.
function ENT:SplitDone(w)
	Stop(self, w)
	if #w.list < SPLIT_MIN_KEEP then return end
	if not EvilFungus.ColonyRoom() then return end

	local part = self:Piece(w)
	if not part then return end

	-- A strand of the piece is the heart of the new colony; prefer one over a patch, which only sleeps strands.
	local seed
	for node in pairs(part) do
		if not node.felt then seed = node break end
	end
	seed = seed or next(part)
	if not seed then return end

	local carved = w.mat:Carve(part)
	local e = EvilFungus.Adopt(carved, self, seed)
	if not e then
		-- The entity failed to spawn; put the piece back rather than losing it.
		w.mat:Absorb(carved)
		return
	end
	for node in pairs(part) do w.sweep.done[node] = true end
	-- A sleeper's nest is left pointing at its strand when that strand is carved off; the sleeper's feeding
	-- follows the strand to whichever mat holds it now, so a kept rag on a split piece keeps giving body.
	self:Forgot(part)
end

-- Debug: the strands the walk covered in the last moment, drawn newest first so the front is what shows.
-- They vanish with the trail, so the lime crosses sweep over the mat instead of piling up.
function ENT:DebugSplit(life)
	local now, w = CurTime(), self.Split
	if not w then return end
	local drawn = 0
	for i = #w.list, 1, -1 do
		local node = w.list[i]
		local at = w.stamp[node]
		-- Stamps run in walk order, so one strand behind the trail means every strand before it is too.
		if not at or now - at >= TRAIL then break end
		if drawn >= 200 then break end
		if not node.dead then
			drawn = drawn + 1
			debugoverlay.Cross(node.pos + node.normal * LIFT, 4, life, TAKEN, true)
		end
	end
end
