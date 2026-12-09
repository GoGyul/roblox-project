-- 직원(플레이어) 관리: 자리 배정, 지금 상태, 돈 벌기, 의심도, 적발, 해고,
--                     월급명세서, 승진, 매점, 도감, 저장
--
-- 0.1초마다 플레이어마다:
--   1. 지금 상태 정하기 (자리에서 고른 행동 / 화장실 / 탕비실 / 어슬렁)
--   2. 상태에 맞게 돈 벌기 (직급이 높을수록 배율 ↑)
--   3. 부장에게 보이면 의심도 올리기 → 100이면 적발
--   4. 방금 복귀했는데 부장이 봤다면 → 아슬아슬 보너스
--
-- 오래 남아야 하는 정보(직급, 통장, 아이템, 도감)는 profile에,
-- 오늘 하루만 쓰는 정보는 today에 들어 있어요.

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local SalaryConfig = require(ReplicatedStorage.Shared.SalaryConfig)
local Deck = require(ReplicatedStorage.Shared.Deck)
local videoDeck = Deck.new(function()
	return #SalaryConfig.VideoQuestions
end)
local ChatTopics = require(ReplicatedStorage.Shared.ChatTopics)
local RateLimit = require(ReplicatedStorage.Shared.RateLimit)
local Matchmaking = require(script.Parent.Matchmaking)
local Npc = require(script.Parent.Npc)
local Profiles = require(script.Parent.Profiles)
local Review = require(script.Parent.Review)
local Snacks = require(script.Parent.Snacks)
local StockMarket = require(script.Parent.StockMarket)

local States = SalaryConfig.States
local Ranks = SalaryConfig.Ranks
local Employees = {}

-- 플레이어가 앉을 자리 순서 (5번 = 뒷줄 가운데: 부장 바로 앞!)
local DESK_PRIORITY = { 5, 4, 6, 2, 1, 3 }
local TICK = 0.1
local AUTOSAVE_SECONDS = 60
local GAME_MINUTES_PER_SECOND = (SalaryConfig.END_MINUTE - SalaryConfig.START_MINUTE) / SalaryConfig.DAY_SECONDS
-- (명세서에 없는 상태로 번 돈은 통장에 안 들어가요! 새 농땡이를 만들면 여기에 꼭 추가)
local PAYSLIP_ORDER = { "work", "blank", "webtoon", "phone", "shopping", "sleep", "recline", "snack", "video", "toilet", "candy", "coffee", "meeting", "rooftop", "street", "lounger", "hiding", "gym", "docs", "chat", "ramen" }
local MOBILE_STATES = { "docs", "chat", "ramen" }
local MAX_TRADE = 1000 -- 한 번에 사고팔 수 있는 최대 주식 수

-- 🛡️ 요청 속도 제한 (해킹 툴로 연타하는 걸 막아요)
local allowAction = RateLimit.new(0.15)
local allowBuy = RateLimit.new(0.3)
local allowEnergy = RateLimit.new(1)
local allowTrade = RateLimit.new(0.15)
local allowMove = RateLimit.new(5)
local allowDeskPlush = RateLimit.new(0.3)

type DayRecord = {
	earned: { [string]: number }, -- 상태별 번 돈
	seconds: { [string]: number }, -- 상태별 보낸 시간
	nearMiss: number, -- 아슬아슬 보너스 합계
	caught: number, -- 오늘 적발 횟수
	chatBonus: number, -- 수다 완주 보너스 합계
	chatTopics: number, -- 오늘 끝까지 나눈 수다 주제 수
	snackBonus: number, -- 간식 완식 보너스 합계
	patrolBonus: number, -- 🔦 순찰 실적 합계
	meetingBonus: number, -- 🎧 화상회의 활약 수당 합계
	meetingCount: number,
	webtoonBonus: number, -- 📺 웹툰 완독 보너스 합계
	webtoonCount: number,
	approvalBonus: number, -- 🖋️ 결재 실적 합계 (함정 서류를 승인하면 마이너스)
	approvalCount: number,
	patrolCatches: number,
	eventBonus: number, -- 돌발 이벤트 보너스 합계 (소방 훈련 대피 등)
	snacksEaten: number,
	stockProfit: number, -- 오늘 주식으로 번(잃은) 돈 (통장에 바로 반영돼서 명세서 합계엔 안 들어가요)
	settled: boolean, -- 오늘 번 돈을 이미 통장에 넣었나 (퇴근 명세서 또는 해고)
	nearMissCount: number?,
	photos: number?, -- 📸 농땡이하다 감사관에게 찍힌 사진
	emptyPhotos: number?, -- 🪑 경고 뒤 도망쳐서 빈자리가 찍힌 사진 (따로 세요)
	accuseWrong: number?, -- 🕶️ 엉뚱한 동료를 감사관으로 의심한 횟수
	shapesPrizes: number?, -- 🧩 오늘 도형 맞추기 상금 받은 횟수
	baseballPrizes: number?, -- ⚾ 오늘 숫자 야구 상금 받은 횟수
	planePrizes: number?, -- ✈️ 오늘 종이비행기 상금 받은 횟수
	hoopPrizes: number?, -- 🏀 오늘 옥상 농구 상금 받은 횟수
}

type EmployeeData = {
	profile: Profiles.Profile,
	canSave: boolean,
	desk: any,
	deskAction: string, -- 자리에서 고른 행동
	returnUntil: number?, -- 복귀 중이면 끝나는 시각
	state: string,
	suspicion: number,
	spawnedOnce: boolean?, -- 캐릭터가 한 번이라도 나왔나
	lateTipped: boolean?, -- 🕟 4시 반 안내를 봤나 (하루 한 번)
	openTipped: boolean?, -- ☀️ 탁 트인 곳 안내를 봤나 (접속당 한 번)
	commuteWalk: boolean?, -- 🚏 오늘 걸어서 출근하기로 했나
	commute: boolean?, -- 🚏 출근길 (아직 자리에 안 앉았어요)
	lunchWarned: boolean?,
	lunchDue: number?, -- 🍚 이 시각까지 단지에 있으면 점심 지각
	workSeconds: number,
	combo: number,
	lastReturnEnd: number?,
	nearMissUsed: boolean,
	slackSince: number?, -- 🕵️ 농땡이로 돈 벌기 시작한 시각 (부장님 감시 확률)
	hunchWarned: boolean?, -- 🤨 오래 농땡이 경고를 보냈나
	pigeonFedToday: boolean?, -- 🐦 오늘 비둘기에게 과자를 줬나 (안 주면 친밀도가 조금 줄어요)
	photoAimUntil: number?, -- 📷 감사관이 카메라를 든 상태 (이 시각에 찰칵)
	sunsetDay: number?, -- 🌅 노을 힐링을 받은 날 (하루 한 번)
	hideTime: number?, -- 📦 상자 속에 있은 시간
	pardonDay: number?, -- 📜 시말서 면제권 쓴 날
	halfDay: number?, -- 🏖️ 반차권 쓴 날
	coffeePassDay: number?, -- ☕ 커피 정기권 쓴 날
	examDay: number?, -- 📚 오늘 시험을 봤나 (하루 한 번)
	exam: any?, -- 📚 보고 있는 시험 { certId, questions, current, right, deadline }
	sensorCooldownUntil: number?, -- 🔔 인기척 센서 다음 진동까지
	hideCooldownUntil: number?, -- 📦 튀어나온 뒤 다시 숨을 수 있는 시각
	sunsetPhotoDay: number?, -- 📸 노을 사진 상금을 받은 날
	photoCooldownUntil: number?,
	photoWatcher: any?, -- 카메라를 든 감사관
	suspicionDanger: boolean?, -- 의심도가 NEAR_MISS_DANGER를 넘었었나 (안 걸리고 내려오면 아슬아슬 탈출)
	hongsamDay: number?, -- 🎁 오늘 홍삼을 드린 날 (하루 한 번)
	lastNearMiss: number?, -- 마지막 아슬아슬 보너스 시각 (쿨타임)
	toiletTime: number,
	away: number, -- 🖥️ 자리 부재 게이지 (0~100)
	awayWarned: boolean, -- 자동 감지 경보를 보냈나
	leeWatch: number, -- 👀 이과장이 내 농땡이를 본 시간 (초)
	leeBribed: boolean, -- ☕ 오늘 커피를 상납했나 (고자질 1번 막아 줘요)
	guardCalmFrom: number?, -- 👮 경비원 보고로 적발된 시각 (os.clock, 한동안 경비원 의심도 쉬어요)
	homeOffice: boolean, -- 🏢 들어올 때 내 회사 사무실이었나 (진급하면 출근할 때 새 회사로 자동 이동)
	moving: boolean, -- 📦 지금 새 회사로 이동 중
	leeCooldownUntil: number, -- 이 시각 전에는 다시 고자질 안 해요
	incomeRate: number, -- 지금 1초에 버는 돈
	incomeKey: string?, -- 💸 지난번에 보낸 수입 내역 (바뀔 때만 다시 보내요)
	buffs: { [string]: boolean }, -- 🏙️ 오늘 마신 카페 음료 (americano, latte, smoothie)
	heldGift: string?, -- 🎁 들고 있는 부장님 선물 (hongsam, flowers, choco)
	flowerDay: number, -- 💐 꽃다발 효과가 있는 날
	ready: boolean, -- 🏢 오늘 출근하기를 눌렀나
	videoQ: { id: number, correct: number, deadline: number }?, -- 🎧 지금 받은 화상회의 질문
	videoNext: number, -- 다음 질문 시각
	videoStreak: number, -- 연속으로 잘 대답한 횟수
	petCooldown: number, -- 🐱 다음에 쓰다듬을 수 있는 시각
	roofCaughtVisit: number, -- 🚪 옥상 순찰에 마지막으로 걸린 순찰 번호
	speed: number, -- ⚡ 오늘의 의심도 속도 (매일 1로 리셋, 사건마다 곱해져요)
	speedLog: { { label: string, delta: number } }, -- 오늘 속도가 바뀐 이유들
	nextDayFactors: { { label: string, delta: number } }, -- 내일 아침에 적용될 것 (회식, 홍삼)
	bossMood: number, -- 🍻 회식 결과: 다음 날 의심도 배율 (1보다 작으면 너그러움)
	bossMoodDay: number, -- 그 배율이 적용되는 날
	coffeeTime: number,
	energyActive: boolean, -- 오늘 에너지 드링크를 마셨나
	activity: { kind: string, untilTime: number?, coworker: any? }?, -- 돌아다니며 하는 농땡이
	chatToken: any?, -- 진행 중인 수다 대화 (바뀌면 대화가 멈춰요)
	chatReact: { id: number, deadline: number, order: { number }, choice: number? }?, -- 🗣️ 지금 떠 있는 맞장구 보기
	chatRecent: { string }?, -- 💬 최근에 나눈 주제 (같은 주제가 연달아 안 나오게)
	whisperCooldownUntil: number?, -- 🤫 친한 동료 귓속말 다음 가능 시각
	whisperGap: number?, -- 🤫 지난 틱의 부장님과의 거리 (다가오는 중인지 보려고)
	heldSnack: { id: string, progress: number }?, -- 들고 있는 간식과 먹은 양(초)
	ramenToday: number,
	gymMachine: string?, -- 🏋️ 지금 쓰는 운동기구 ID (SalaryConfig.GymMachines)
	gymSeconds: number?, -- 🏋️ 운동 게이지 (초, 다 차면 스탯 +1, 기구에서 내리면 0)
	gymLastMachine: string?, -- 🏋️ 게이지를 채우던 기구
	fired: boolean,
	today: DayRecord,
}

local function newDay(): DayRecord
	return { earned = {}, seconds = {}, nearMiss = 0, nearMissCount = 0, photos = 0, emptyPhotos = 0, accuseWrong = 0, caught = 0, chatBonus = 0, chatTopics = 0, snackBonus = 0, patrolBonus = 0, patrolCatches = 0, approvalBonus = 0, approvalCount = 0, webtoonBonus = 0, webtoonCount = 0, meetingBonus = 0, meetingCount = 0, eventBonus = 0, snacksEaten = 0, stockProfit = 0, settled = false }
end

local function inZone(zone: BasePart, position: Vector3): boolean
	local offset = zone.CFrame:PointToObjectSpace(position)
	return math.abs(offset.X) <= zone.Size.X / 2 and math.abs(offset.Y) <= zone.Size.Y / 2 and math.abs(offset.Z) <= zone.Size.Z / 2
end

local function pick<T>(list: { T }): T
	return list[math.random(1, #list)]
end

function Employees.start(office, boss, dayCycle, remotes, coworkers, events, lee)
	-- 지금 사무실 건물 안에 있나? (사무실에서 벌어지는 일 알림은 안에 있는 사람만)
	function Employees.inOffice(player: Player): boolean
		local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
		return root ~= nil and office.insideOffice(root.Position)
	end
	-- 👔 임원실 안인가 (임원실이 없는 사무실이면 항상 false)
	Employees.inExecRoom = function(position: Vector3): boolean
		for _, zonePart in office.execZones or { office.execZone } do
			local offset = position - zonePart.Position
			if math.abs(offset.X) <= zonePart.Size.X / 2 and math.abs(offset.Z) <= zonePart.Size.Z / 2 and math.abs(offset.Y) <= zonePart.Size.Y then
				return true
			end
		end
		return false
	end
	Employees.hooks = {} :: { printer: ((Player) -> boolean)?, caught: ((Player) -> ())? } -- Missions가 채워요
	local data: { [Player]: EmployeeData } = {}
	local videoFail: (Player, EmployeeData, string) -> () -- 🎧 아래에서 정의
	local endActivity: (EmployeeData) -> () -- 아래에서 정의 (나갈 때 정리에서도 써요)

	-- 📅 하루 한 번 제한 기록: 내 근무일(profile.stats.days) 기준이라 다시 들어오거나 서버를 옮겨도 그대로예요
	-- 📅 휴가로 잡힌 근무일이 지금 근무일 번호와 같은가
	--   (근무일 번호는 퇴근 정산 때 하나 늘어서, 휴가 전날 퇴근 뒤 ~ 휴가 날 퇴근까지 true예요)
	local function onLeave(d: EmployeeData): boolean
		local booked = d.profile.leaveBooked or 0
		return booked ~= 0 and booked == d.profile.stats.days
	end
	-- 📅 지금 휴가 중인가 (휴가 날 출근 시간 ~ 퇴근 정산 전)
	local function leaveNow(d: EmployeeData): boolean
		return onLeave(d) and not d.today.settled
	end
	-- 📅 앞으로 쓸 휴가가 잡혀 있나 (아직 시작 안 함 → 취소할 수 있어요)
	local function leaveUpcoming(d: EmployeeData): boolean
		local booked = d.profile.leaveBooked or 0
		return booked > d.profile.stats.days or (booked ~= 0 and booked == d.profile.stats.days and d.today.settled == true)
	end
	local function daily(d: EmployeeData): { [string]: any }
		local profile = d.profile
		if typeof(profile.daily) ~= "table" or profile.daily.day ~= profile.stats.days then
			profile.daily = { day = profile.stats.days }
		end
		return profile.daily
	end
	-- 🏋️ 체력 스탯 효과 값 (profile.fitness에 칸이 없어도 0으로)
	local function fitnessEffect(d: EmployeeData, effectId: string): number
		return SalaryConfig.fitnessEffectFor(d.profile.fitness, effectId)
	end
	local deskOwner: { [number]: Player } = {}

	---------------------------------------------------------------- 도우미
	local function rankOf(d: EmployeeData)
		return Ranks[d.profile.rank]
	end

	local function hasItem(d: EmployeeData, itemId: string): boolean
		if d.profile.items[itemId] ~= true then
			return false
		end
		local untilDay = d.profile.itemUntil[itemId]
		return untilDay == nil or d.profile.stats.days < untilDay
	end

	-- ⏳ 남은 사용 기한 (오늘 포함 며칠). 기한이 없는 물건은 nil
	local function itemDaysLeft(d: EmployeeData, itemId: string): number?
		local untilDay = d.profile.itemUntil[itemId]
		if d.profile.items[itemId] ~= true or untilDay == nil then
			return nil
		end
		return math.max(0, untilDay - d.profile.stats.days)
	end

	-- ⏳ 기한이 끝난 사무용품 정리 (돌아온 날·퇴근 정산 뒤). 끝난 물건 이름 목록을 돌려줘요
	local function expireItems(d: EmployeeData): { string }
		local profile = d.profile
		local ended = {}
		for itemId, owned in profile.items do
			local item = SalaryConfig.getItem(itemId)
			if owned ~= true or not item or item.consumable or not item.days then
				continue
			end
			local untilDay = profile.itemUntil[itemId]
			if untilDay == nil then
				profile.itemUntil[itemId] = profile.stats.days + item.days -- 예전에 산 물건: 오늘부터 기한 시작
			elseif profile.stats.days >= untilDay then
				profile.items[itemId] = nil
				profile.itemUntil[itemId] = nil
				profile.deskHidden[itemId] = nil
				if itemId == "dummy_pro" then
					profile.deskHidden.dummy = nil -- 마네킹이 끝나면 서랍에 있던 인형이 다시 의자에 앉아요
				end
				table.insert(ended, `{item.emoji} {item.name}`)
			end
		end
		return ended
	end

	-- 🪑 산 사무용품이 지금 책상에 놓여 있나 (치워 두면 안 보여요)
	--   🧸/👔 인형은 의자에 앉혀 둬야 효과가 있어요. 다른 사무용품은 치워도 효과는 그대로예요.
	local function onDesk(d: EmployeeData, itemId: string): boolean
		return hasItem(d, itemId) and d.profile.deskHidden[itemId] ~= true
	end

	-- 👔 의자에 앉아 있는 인형 (최고급 마네킹이 우선)
	local function seatedDoll(d: EmployeeData): string?
		if onDesk(d, "dummy_pro") then
			return "dummy_pro"
		elseif onDesk(d, "dummy") then
			return "dummy"
		end
		return nil
	end

	-- 📚 자격증이 있나
	local function hasCert(d: EmployeeData, certId: string): boolean
		return d.profile.certs[certId] == true
	end
	-- 오늘 채워야 하는 업무 시간 (📈 PMP면 -10%)
	local function quotaOf(d: EmployeeData): number
		return math.floor(rankOf(d).quota * (if hasCert(d, "pmp") then 0.9 else 1))
	end

	-- 🖥️ 책상 장비 효과 값 (안 샀으면 0)
	local function upgradeValue(d: EmployeeData, upgradeId: string): number
		local level = d.profile.deskUpgrades[upgradeId] or 0
		local upgrade = SalaryConfig.getDeskUpgrade(upgradeId)
		local info = upgrade and upgrade.levels[level]
		return if info then info.value else 0
	end

	-- 🖥️ 자리 부재 게이지가 0 → 100%까지 차는 시간
	local function awayLimit(d: EmployeeData): number
		local doll = seatedDoll(d)
		local limit = if doll == "dummy_pro"
			then SalaryConfig.AWAY_SECONDS_DUMMY_PRO
			elseif doll == "dummy" then SalaryConfig.AWAY_SECONDS_DUMMY
			else SalaryConfig.AWAY_SECONDS
		return limit * (1 + fitnessEffect(d, "away")) -- 🔋 지구력: 게이지가 천천히 차요 (최대 +40%)
	end

	-- 💸 돈이 모자랄 때: 창 안의 작은 글씨만으로는 놓치기 쉬워서 화면 가운데에 크게 알려요
	local function broke(player: Player, need: number?)
		remotes.Broke:FireClient(player, need)
	end

	-- 🏪 매점 계산대 앞인가 (눈치물산은 12층 매점과 상가 1층 편의점 두 곳)
	local function nearStore(position: Vector3): boolean
		for key, spot in office.shops do
			if (spot.shopId or key) == "store" and (position - spot.counter.Position).Magnitude <= 12 then
				return true
			end
		end
		return false
	end

	-- 📸 오늘 감사 보고서(처벌)가 정해졌나? 농땡이 사진 2장 이상 또는 빈자리 사진 3장 이상
	local function auditReported(d: EmployeeData): boolean
		return (d.today.photos or 0) >= SalaryConfig.AUDIT_REPORT_AT or (d.today.emptyPhotos or 0) >= SalaryConfig.AUDIT_EMPTY_REPORT_AT
	end

	-- 오늘 지금까지 번 돈 (기본급 빼고, 아직 통장에 안 들어간 돈)
	local function runningTotal(d: EmployeeData): number
		local total = 0
		for _, amount in d.today.earned do
			total += amount
		end
		local auditReport = if auditReported(d) then SalaryConfig.caughtPenalty(d.profile.rank) else 0
		return total + d.today.nearMiss + d.today.chatBonus + d.today.snackBonus + (d.today.patrolBonus or 0) + (d.today.approvalBonus or 0) + (d.today.webtoonBonus or 0) + (d.today.meetingBonus or 0) + d.today.eventBonus - d.today.caught * SalaryConfig.caughtPenalty(d.profile.rank) - auditReport
	end

	local function getHumanoid(player: Player): Humanoid?
		local character = player.Character
		return character and character:FindFirstChildOfClass("Humanoid")
	end

	local function isSeated(player: Player, d: EmployeeData): boolean
		local humanoid = getHumanoid(player)
		return humanoid ~= nil and d.desk.seat.Occupant == humanoid
	end

	-- 화장실 변기에 앉아 있나?
	local function isOnToilet(player: Player): boolean
		local humanoid = getHumanoid(player)
		if not humanoid then
			return false
		end
		for _, seat in office.toiletSeats do
			if seat.Occupant == humanoid then
				return true
			end
		end
		return false
	end

	-- 도감에 새 항목 기록 (처음일 때만 알림)
	local function unlock(player: Player, d: EmployeeData, entryId: string, emoji: string, name: string)
		if d.profile.collection[entryId] then
			return
		end
		d.profile.collection[entryId] = true
		remotes.Unlocked:FireClient(player, emoji, name)
	end

	local function unlockAchievement(player: Player, d: EmployeeData, achievementId: string)
		for _, achievement in SalaryConfig.Achievements do
			if achievement.id == achievementId then
				unlock(player, d, achievementId, achievement.emoji, achievement.name)
				return
			end
		end
	end

	-- 머리 위 이모지
	local function updateBubble(player: Player, state: string)
		local character = player.Character
		local head = character and character:FindFirstChild("Head")
		if not head then
			return
		end
		local bubble = head:FindFirstChild("StateBubble") :: BillboardGui?
		if not bubble then
			bubble = Instance.new("BillboardGui")
			bubble.Name = "StateBubble"
			bubble.Size = UDim2.fromOffset(60, 40)
			bubble.StudsOffset = Vector3.new(0, 2.4, 0)
			bubble.MaxDistance = 80
			local label = Instance.new("TextLabel")
			label.Name = "Emoji"
			label.Size = UDim2.fromScale(1, 1)
			label.BackgroundTransparency = 1
			label.TextScaled = true
			label.Parent = bubble
			bubble.Parent = head
		end
		((bubble :: BillboardGui):FindFirstChild("Emoji") :: TextLabel).Text = States[state].emoji
	end

	-- 클라이언트 화면에 보여 줄 값들을 속성으로 내보내요
	local function publish(player: Player, d: EmployeeData)
		local todayMoney = runningTotal(d)
		local profile = d.profile
		local nextRank = Ranks[profile.rank + 1]

		player:SetAttribute("SalaryState", d.state)
		player:SetAttribute("IncomeRate", math.floor(d.incomeRate * 10 + 0.5) / 10)
		player:SetAttribute("SalaryAction", d.deskAction)
		player:SetAttribute("Suspicion", math.floor(d.suspicion))
		player:SetAttribute("Warnings", profile.warnings)
		player:SetAttribute("TodayMoney", math.floor(todayMoney))
		player:SetAttribute("TotalMoney", math.floor(profile.money))
		player:SetAttribute("WorkSeconds", math.floor(d.workSeconds))
		player:SetAttribute("WorkQuota", quotaOf(d))
		player:SetAttribute("HalfDay", daily(d).halfday == true) -- 🏖️ 반차 중
		player:SetAttribute("OnLeave", leaveNow(d) or (dayCycle.waiting and onLeave(d))) -- 📅 오늘 휴가 (휴가 날 아침 출근 창도 숨겨요)
		player:SetAttribute("LeaveDays", profile.leaveDays or 0)
		player:SetAttribute("LeaveProgress", profile.leaveProgress or 0)
		player:SetAttribute("LeaveEvery", SalaryConfig.leaveEvery(profile.rank))
		player:SetAttribute("LeaveBooked", leaveUpcoming(d)) -- (앞으로 쓸 휴가가 잡혀 있나)
		player:SetAttribute("DailyTarget", SalaryConfig.dailyTarget(profile.rank))
		player:SetAttribute("Combo", d.combo)
		player:SetAttribute("AccuseLeft", math.max(0, SalaryConfig.AUDIT_WRONG_MAX - (d.today.accuseWrong or 0))) -- 🕶️ 감사관 카드
		local showPhotos = events:is("audit") or (d.today.photos or 0) > 0 or (d.today.emptyPhotos or 0) > 0
		player:SetAttribute("AuditPhotos", if showPhotos then d.today.photos or 0 else -1) -- 📸 (-1이면 안 보여요)
		player:SetAttribute("AuditEmptyPhotos", d.today.emptyPhotos or 0) -- 🪑
		player:SetAttribute("AuditReported", auditReported(d))
		player:SetAttribute("NearMissLeft", math.max(0, SalaryConfig.NEAR_MISS_DAILY_MAX - (d.today.nearMissCount or 0))) -- 🔥 콤보 설명창
		player:SetAttribute("Seated", isSeated(player, d))
		player:SetAttribute("Fired", d.fired)
		player:SetAttribute("Rank", profile.rank)
		player:SetAttribute("Rebirths", profile.rebirths) -- 🔁 📮 사표 창
		local seenEndings = {}
		for endingId in profile.endings do
			table.insert(seenEndings, endingId)
		end
		table.sort(seenEndings)
		player:SetAttribute("Endings", table.concat(seenEndings, ","))
		player:SetAttribute("XP", math.floor(profile.xp))
		player:SetAttribute("NextXP", if nextRank then nextRank.xp else 0)
		player:SetAttribute("Energy", profile.energy)
		player:SetAttribute("EnergyActive", d.energyActive)
		player:SetAttribute("CanSave", d.canSave)
		player:SetAttribute("OnToilet", isOnToilet(player))
		player:SetAttribute("AwayGauge", math.floor(d.away))
		player:SetAttribute("GymMachine", if d.state == "gym" then d.gymMachine or "" else "") -- 🏋️ 운동 자세 (Poses)
		local buffText = ""
		for _, shopId in { "cafe", "cafe1f", "truck" } do -- ☕ 눈치 커피 · 골목 커피 · 🚚 푸드트럭
			for _, item in SalaryConfig.StreetShops[shopId].items do
				if d.buffs[item.id] then
					buffText ..= item.emoji
				end
			end
		end
		player:SetAttribute("Buffs", buffText)
		local gift = d.heldGift and SalaryConfig.getStreetItem("store", d.heldGift)
		local veggie = d.heldGift and string.match(d.heldGift, "^veggie_(.+)$")
		local veggieSeed = veggie and SalaryConfig.getSeed(veggie)
		player:SetAttribute("HeldGift", if gift then gift.emoji elseif veggieSeed then veggieSeed.emoji else "")
		player:SetAttribute("HeldGiftId", d.heldGift or "")
		player:SetAttribute("LeeWatch", math.clamp(d.leeWatch / SalaryConfig.LEE_NOTICE, 0, 1))
		player:SetAttribute("LeeBribed", d.leeBribed)
		player:SetAttribute("CoffeePass", daily(d).coffee == true) -- 🎟️ 커피 정기권 (이과장 경고 문구용)
		local held = d.heldSnack
		local heldInfo = held and SalaryConfig.getSnack(held.id)
		player:SetAttribute("HeldSnack", if heldInfo then heldInfo.id else "")
		player:SetAttribute("SnackProgress", if held and heldInfo then math.clamp(held.progress / heldInfo.seconds, 0, 1) else 0)
		for _, item in SalaryConfig.Items do
			if not item.consumable then
				player:SetAttribute(`Item_{item.id}`, hasItem(d, item.id))
				player:SetAttribute(`Desk_{item.id}`, onDesk(d, item.id))
				player:SetAttribute(`ItemDays_{item.id}`, itemDaysLeft(d, item.id) or 0)
			end
		end
	end

	-- 도감은 자주 안 바뀌니 바뀔 때만 따로 보내요
	local function publishCollection(player: Player, d: EmployeeData)
		player:SetAttribute("Collection", HttpService:JSONEncode(d.profile.collection))
		player:SetAttribute("Pigeons", HttpService:JSONEncode(d.profile.pigeons)) -- 🐦 관찰 노트
		player:SetAttribute("PigeonFeeds", d.profile.pigeonFeeds)
		player:SetAttribute("PigeonTreasures", HttpService:JSONEncode(d.profile.pigeonTreasures)) -- 🎁 🐦 비둘기 보물
		player:SetAttribute("Garden", HttpService:JSONEncode(d.profile.garden)) -- 🌱 텃밭 (화면이 화분을 그려요)
		player:SetAttribute("GardenToday", d.profile.stats.days)
		player:SetAttribute("ParkGarden", HttpService:JSONEncode(d.profile.parkBeds)) -- 🌷 공원 화단 (화면이 꽃을 그려요)
		player:SetAttribute("Scenes", HttpService:JSONEncode(d.profile.scenes)) -- 🔭 관찰 일지
		if Employees.hooks.collectionChanged then
			Employees.hooks.collectionChanged(player, d) -- 🏆 새 업적으로 칭호가 풀리면 명패도 갱신
		end
		player:SetAttribute("DeskUpgrades", HttpService:JSONEncode(d.profile.deskUpgrades)) -- 🖥️ 책상 장비
		player:SetAttribute("Certs", HttpService:JSONEncode(d.profile.certs)) -- 📚 딴 자격증
		player:SetAttribute("Friendship", HttpService:JSONEncode(d.profile.friendship or {})) -- 🤝 동료 친밀도
		player:SetAttribute("Fitness", HttpService:JSONEncode(d.profile.fitness)) -- 🏋️ 체력 스탯
		player:SetAttribute("GymSets", daily(d).gymSets or 0) -- 📅 오늘 스탯이 오른 운동 횟수
	end

	---------------------------------------------------------------- 🔔 알림함 (어디서든 Employees.pushNotice로 한 줄 알림을 남겨요)
	--   profile.notices에 저장 (최근 30개) → "Notices" 속성(JSON)으로 화면에 보내요. 오른쪽 위 🔔 종에 빨간 숫자가 떠요.
	local function publishNotices(player: Player, d: EmployeeData)
		player:SetAttribute("Notices", HttpService:JSONEncode(d.profile.notices))
	end
	-- emoji: 앞에 붙는 그림 / text: 짧은 한 줄 / kind: 종류 (예: "delivery", 나중에 걸러 볼 때)
	local function pushNotice(player: Player, emoji: string, text: string, kind: string?)
		local d = data[player]
		if not d then
			return
		end
		local notices = d.profile.notices
		table.insert(notices, {
			e = emoji,
			t = text,
			k = kind or "",
			day = math.max(1, dayCycle.day), -- 📅 몇 일차 (화면 시계와 같은 날짜)
			min = math.floor(dayCycle.minute), -- 🕘 게임 속 시각 (분)
			read = false,
		})
		while #notices > SalaryConfig.NOTICE_MAX do
			table.remove(notices, 1) -- 오래된 것부터 지워요
		end
		publishNotices(player, d)
	end
	Employees.pushNotice = pushNotice
	-- 🔔 알림 창을 열면 모두 읽음
	remotes.NoticeRead.OnServerEvent:Connect(function(player: Player)
		local d = data[player]
		if not d then
			return
		end
		local changed = false
		for _, notice in d.profile.notices do
			if notice.read ~= true then
				notice.read = true
				changed = true
			end
		end
		if changed then
			publishNotices(player, d)
		end
	end)

	-- ⚡ 오늘의 의심도 속도 바꾸기 (합연산: delta > 0 이면 빨라지고, < 0 이면 느려져요)
	--   quiet: 화면 팝업 없이 (아침 출근 때 한꺼번에 적용할 때)
	local function adjustSpeed(player: Player, d: EmployeeData, key: string, quiet: boolean?, overrideDelta: number?, overrideLabel: string?)
		local info = SalaryConfig.SpeedFactors[key]
		local delta = overrideDelta or (info and info.delta) or 0
		local label = overrideLabel or (info and info.label) or key
		if math.abs(delta) < 0.001 then
			return
		end
		-- (소수점 오차가 쌓이지 않게 0.01 단위로 맞춰요)
		d.speed = math.clamp(math.floor((d.speed + delta) * 100 + 0.5) / 100, SalaryConfig.SPEED_MIN, SalaryConfig.SPEED_MAX)
		table.insert(d.speedLog, { label = label, delta = delta })
		player:SetAttribute("SuspicionSpeed", d.speed)
		player:SetAttribute("SpeedLog", HttpService:JSONEncode(d.speedLog))
		if not quiet then
			remotes.SpeedChange:FireClient(player, label, delta, d.speed)
		end
	end
	Employees.adjustSpeed = adjustSpeed

	-- 내일 아침에 적용할 속도 변화 예약 (🍻 회식, 🎁 홍삼)
	local function reserveSpeed(d: EmployeeData, key: string, overrideDelta: number?)
		local info = SalaryConfig.SpeedFactors[key]
		table.insert(d.nextDayFactors, { label = info.label, delta = overrideDelta or info.delta })
	end

	-- 가진 주식도 바뀔 때만 보내요
	-- 🧸 인형: 가진 인형과 책상 진열 목록 (바뀔 때만 보내요)
	local function publishPlushies(player: Player, d: EmployeeData)
		player:SetAttribute("Plushies", HttpService:JSONEncode(d.profile.plushies))
		player:SetAttribute("DeskPlushies", HttpService:JSONEncode(d.profile.deskPlushies))
		player:SetAttribute("Tickets", d.profile.tickets) -- 🎟️ 오락실 티켓도 같이
	end

	-- 🧸 책상 위에 진열한 인형 만들기 (모니터 양옆과 왼쪽 앞)
	local DESK_SPOTS = { Vector3.new(-3.6, 0, 0.2), Vector3.new(3.6, 0, 0.2), Vector3.new(-2.9, 0, 1.4) } -- (액자·소품과 안 겹치게)
	local function buildDeskPlushies(d: EmployeeData)
		local deskModel = d.desk.model
		local folder = deskModel:FindFirstChild("Plushies")
		if folder then
			folder:Destroy()
		end
		folder = Instance.new("Folder")
		folder.Name = "Plushies"
		folder.Parent = deskModel
		local seat = d.desk.seat
		local top = seat.Position + Vector3.new(0, 1.5, -SalaryConfig.DESK_SEAT_OFFSET) -- 책상 윗면 가운데
		for i, plushId in d.profile.deskPlushies do
			local plush = SalaryConfig.getPlush(plushId)
			local spot = DESK_SPOTS[i]
			if not plush or not spot then
				continue
			end
			local base = top + spot
			local function ball(size: number, offset: Vector3, color: Color3): BasePart
				local part = Instance.new("Part")
				part.Shape = Enum.PartType.Ball
				part.Size = Vector3.new(size, size, size)
				part.Position = base + offset
				part.Color = color
				part.Material = Enum.Material.Fabric
				part.Anchored = true
				part.CanCollide = false
				part.CanQuery = false
				part.CanTouch = false
				part.Parent = folder
				return part
			end
			ball(0.8, Vector3.new(0, 0.4, 0), plush.color) -- 몸
			local head = ball(0.6, Vector3.new(0, 1, 0), plush.color) -- 머리
			ball(0.25, Vector3.new(-0.2, 1.3, 0), plush.color) -- 귀
			ball(0.25, Vector3.new(0.2, 1.3, 0), plush.color)
			local tag = Instance.new("BillboardGui")
			tag.Size = UDim2.fromOffset(28, 28)
			tag.StudsOffset = Vector3.new(0, 0.9, 0)
			tag.MaxDistance = 25
			tag.Parent = head
			local label = Instance.new("TextLabel")
			label.Size = UDim2.fromScale(1, 1)
			label.BackgroundTransparency = 1
			label.TextScaled = true
			label.Text = plush.emoji
			label.Parent = tag
		end
	end

	-- 🧰 산 사무용품을 책상 위에 보여 줘요 (효과가 켜져 있다는 표시)
	--   🌱 화분 · 🥤 텀블러 · 🖥️ 모니터 가리개 · 🎧 이어폰 · 🧸 대리 출석 인형(자리 비우면 의자에 앉아 있어요)
	local function buildDeskItems(d: EmployeeData)
		local deskModel = d.desk.model
		local old = deskModel:FindFirstChild("Items")
		if old then
			old:Destroy()
		end
		local folder = Instance.new("Folder")
		folder.Name = "Items"
		folder.Parent = deskModel
		local seat = d.desk.seat
		local top = seat.Position + Vector3.new(0, 1.5, -SalaryConfig.DESK_SEAT_OFFSET) -- 책상 윗면 가운데
		local function part(size: Vector3, position: Vector3, color: Color3, props: { [string]: any }?): BasePart
			local p = Instance.new("Part")
			p.Size = size
			p.Position = position
			p.Color = color
			p.Anchored = true
			p.CanCollide = false
			p.CanQuery = false
			p.CanTouch = false
			p.Material = Enum.Material.SmoothPlastic
			for key, value in props or {} do
				(p :: any)[key] = value
			end
			p.Parent = folder
			return p
		end
		if onDesk(d, "plant") then
			part(Vector3.new(0.7, 0.7, 0.7), top + Vector3.new(3.4, 0.35, 1.1), Color3.fromRGB(200, 120, 70))
			part(Vector3.new(1, 1, 1), top + Vector3.new(3.4, 1.1, 1.1), Color3.fromRGB(70, 160, 70), { Shape = Enum.PartType.Ball, Material = Enum.Material.Grass })
		end
		if onDesk(d, "tumbler") then
			part(Vector3.new(0.45, 0.8, 0.45), top + Vector3.new(2.4, 0.4, 1.2), Color3.fromRGB(80, 170, 220), { Shape = Enum.PartType.Cylinder, Orientation = Vector3.new(0, 0, 90) })
		end
		if onDesk(d, "cover") then
			-- 모니터 양옆을 감싸는 가리개
			for _, dx in { -1.5, 1.5 } do
				part(Vector3.new(0.15, 2, 0.9), top + Vector3.new(dx, 1.1, -0.85), Color3.fromRGB(40, 40, 50))
			end
			part(Vector3.new(3.15, 0.15, 0.9), top + Vector3.new(0, 2.15, -0.85), Color3.fromRGB(40, 40, 50))
		end
		if onDesk(d, "earphones") then
			part(Vector3.new(0.9, 0.12, 0.25), top + Vector3.new(-1.6, 0.06, 1.3), Color3.fromRGB(30, 30, 35))
			for _, dx in { -2.0, -1.2 } do
				part(Vector3.new(0.3, 0.3, 0.3), top + Vector3.new(dx, 0.15, 1.3), Color3.fromRGB(230, 60, 60), { Shape = Enum.PartType.Ball })
			end
		end
		local doll = seatedDoll(d)
		if doll then
			-- 🧸 대리 출석 인형 / 👔 최고급 마네킹: 내가 자리를 비우면 의자에 앉아 있어요
			local base = seat.Position + Vector3.new(0, 0.5, 0)
			local pieces: { BasePart } = {}
			local arms: { { part: BasePart, hand: BasePart, home: Vector3 } } = {}
			local function add(p: BasePart): BasePart
				table.insert(pieces, p)
				return p
			end
			if doll == "dummy_pro" then
				-- 정장 차림 마네킹: 몸·셔츠·넥타이·머리·머리카락·안경·다리, 키보드 쪽으로 뻗은 두 팔
				local suit = Color3.fromRGB(35, 40, 60)
				local skin = Color3.fromRGB(235, 205, 175)
				add(part(Vector3.new(1.9, 2, 1.1), base + Vector3.new(0, 1.1, 0.1), suit, { Material = Enum.Material.Fabric }))
				add(part(Vector3.new(0.6, 1.5, 0.05), base + Vector3.new(0, 1.3, -0.47), Color3.fromRGB(245, 245, 245)))
				add(part(Vector3.new(0.22, 1.1, 0.06), base + Vector3.new(0, 1.25, -0.5), Color3.fromRGB(190, 40, 50)))
				add(part(Vector3.new(1.25, 1.25, 1.25), base + Vector3.new(0, 2.75, 0.05), skin, { Shape = Enum.PartType.Ball, Material = Enum.Material.SmoothPlastic }))
				add(part(Vector3.new(1.3, 0.45, 1.3), base + Vector3.new(0, 3.25, 0.12), Color3.fromRGB(40, 30, 25), { Material = Enum.Material.Fabric }))
				add(part(Vector3.new(0.95, 0.12, 0.05), base + Vector3.new(0, 2.85, -0.6), Color3.fromRGB(20, 20, 20)))
				for _, dx in { -0.45, 0.45 } do
					add(part(Vector3.new(0.7, 0.55, 1.6), base + Vector3.new(dx, 0.2, -0.6), suit, { Material = Enum.Material.Fabric })) -- 허벅지
					add(part(Vector3.new(0.3, 0.3, 0.05), base + Vector3.new(dx * 0.65, 2.85, -0.62), Color3.fromRGB(60, 60, 70))) -- 안경알
				end
				for _, dx in { -1.05, 1.05 } do
					local home = base + Vector3.new(dx * 0.85, 1.45, -1.05)
					local arm = add(part(Vector3.new(0.45, 0.45, 1.9), home, suit, { Material = Enum.Material.Fabric }))
					local hand = add(part(Vector3.new(0.4, 0.3, 0.4), home + Vector3.new(0, -0.05, -1.05), skin)) -- 손
					table.insert(arms, { part = arm, hand = hand, home = home })
				end
			else
				add(part(Vector3.new(1.6, 1.8, 1), base + Vector3.new(0, 1, 0), Color3.fromRGB(80, 110, 160), { Material = Enum.Material.Fabric }))
				add(part(Vector3.new(1.2, 1.2, 1.2), base + Vector3.new(0, 2.5, 0), Color3.fromRGB(240, 210, 180), { Shape = Enum.PartType.Ball, Material = Enum.Material.Fabric }))
			end
			local away = false
			local function refresh()
				away = seat.Occupant == nil
				for _, piece in pieces do
					piece.Transparency = if away then 0 else 1
				end
			end
			refresh()
			local connection
			connection = seat:GetPropertyChangedSignal("Occupant"):Connect(function()
				if not folder.Parent then
					connection:Disconnect()
					return
				end
				refresh()
			end)
			folder.Destroying:Connect(function()
				connection:Disconnect() -- 다시 지을 때 예전 연결이 쌓이지 않게
			end)
			if #arms > 0 then
				-- ⌨️ 타닥타닥: 두 팔(손 포함)이 번갈아 키보드를 두드려요
				task.spawn(function()
					local tick = 0
					while folder.Parent do
						task.wait(0.14)
						if away then
							tick += 1
							for index, arm in arms do
								local up = if (tick + index) % 2 == 0 then 0.18 else 0
								arm.part.Position = arm.home + Vector3.new(0, up, 0)
								arm.hand.Position = arm.home + Vector3.new(0, up - 0.05, -1.05)
							end
						end
					end
				end)
			end
		end
	end

	-- 🎒 포장 커피 · 수면제 · 수면제 커피 개수
	local function publishBag(player: Player, d: EmployeeData)
		d.profile.bag = d.profile.bag or {}
		player:SetAttribute("Bag", HttpService:JSONEncode(d.profile.bag))
	end
	-- 🎁 🎒 경비원 선물 개수
	local function publishGuardGifts(player: Player, d: EmployeeData)
		player:SetAttribute("GuardGifts", HttpService:JSONEncode(d.profile.guardGifts))
	end
	-- 🌱 🎒 씨앗 개수
	local function publishSeeds(player: Player, d: EmployeeData)
		player:SetAttribute("Seeds", HttpService:JSONEncode(d.profile.seeds))
	end
	-- 🍪 🎒 비둘기 과자 개수
	local function publishPigeonSnacks(player: Player, d: EmployeeData)
		player:SetAttribute("PigeonSnacks", HttpService:JSONEncode(d.profile.pigeonSnacks))
	end
	-- 🌷 🎒 꽃씨 개수 + 🧪 거름 개수
	local function publishFlowers(player: Player, d: EmployeeData)
		player:SetAttribute("FlowerSeeds", HttpService:JSONEncode(d.profile.flowerSeeds))
		player:SetAttribute("Fertilizer", d.profile.fertilizer)
	end

	local function publishStocks(player: Player, d: EmployeeData)
		player:SetAttribute("StockHoldings", HttpService:JSONEncode(d.profile.stocks))
		player:SetAttribute("StockCost", HttpService:JSONEncode(d.profile.stockCost))
		player:SetAttribute("StockProfitTotal", math.floor(d.profile.stats.stockProfit))
	end

	local pendingSaves = 0
	local function save(player: Player, d: EmployeeData)
		if not d.canSave then
			return
		end
		-- 하루 중간에 나가도 오늘 번 돈이 사라지지 않게 "정산 대기" 금액으로 같이 저장해요.
		-- 다음에 들어오면 통장에 넣어 줘요.
		local unsettled = if d.today.settled or d.fired then 0 else runningTotal(d)
		d.profile.unsettled = math.max(0, math.floor(unsettled))
		pendingSaves += 1
		Profiles.save(player, d.profile)
		pendingSaves -= 1
	end

	---------------------------------------------------------------- 🚚 쇼핑몰 주문 → 다음 근무일 📦 택배 보관함 도착
	--   profile.orders = { { id, kind = "decor"|"upgrade", itemId, day, arrived? } }
	--   주문한 날(day)보다 근무일이 지나면(출근·입장 때) arrived = true → Delivery 모듈이 보관함에 상자를 놓아요
	local function publishOrders(player: Player, d: EmployeeData)
		player:SetAttribute("Orders", HttpService:JSONEncode(d.profile.orders))
		player:SetAttribute("OrdersToday", daily(d).orders or 0)
	end
	-- 이 물건(장비)이 주문해 둔(배송 중·도착한) 개수
	local function orderCount(d: EmployeeData, kind: string, itemId: string): number
		local count = 0
		for _, order in d.profile.orders do
			if order.kind == kind and order.itemId == itemId then
				count += 1
			end
		end
		return count
	end
	-- 돈은 바로 내고, 물건은 다음 근무일에 와요. label: 화면에 보여 줄 물건 이름
	local function placeOrder(player: Player, d: EmployeeData, kind: string, itemId: string, price: number, label: string): (boolean, string)
		if d.fired then
			return false, "지금은 주문할 수 없어요."
		end
		if d.state ~= "shopping" then
			return false, "🛒 [온라인 쇼핑] 중에만 주문돼요"
		end
		local today = daily(d)
		if (today.orders or 0) >= SalaryConfig.SHOP_DAILY_ORDERS then
			return false, `🚚 오늘 주문은 {SalaryConfig.SHOP_DAILY_ORDERS}번까지! 내일 또 와요`
		end
		if d.profile.money < price then
			broke(player, price)
			return false, `통장 잔고가 부족해요. 😢 ({price}원 필요)`
		end
		d.profile.money -= price
		today.orders = (today.orders or 0) + 1
		d.profile.orderSeq += 1
		table.insert(d.profile.orders, { id = d.profile.orderSeq, kind = kind, itemId = itemId, day = d.profile.stats.days })
		publish(player, d)
		publishOrders(player, d)
		task.spawn(save, player, d)
		return true, `🚚 {label} 주문 완료! 내일 회사로 와요 ({today.orders}/{SalaryConfig.SHOP_DAILY_ORDERS})`
	end

	-- 📦 근무일이 지난 주문은 도착! (출근할 때 · 들어올 때) → 🔔 알림 + 보관함에 상자
	local function arriveOrders(player: Player, d: EmployeeData)
		local count = 0
		for _, order in d.profile.orders do
			if order.arrived ~= true and order.day < d.profile.stats.days then
				order.arrived = true
				count += 1
			end
		end
		publishOrders(player, d)
		if count > 0 then
			local text = if count > 1 then `택배 {count}개 도착! 📦 택배 보관함에서 받아 가요` else "택배 도착! 📦 택배 보관함에서 받아 가요"
			pushNotice(player, "🚚", text, "delivery")
			task.delay(5, function()
				if player.Parent then
					remotes.Notify:FireClient(player, `🚚 {text}`)
				end
			end)
		end
		if Employees.hooks.ordersChanged then
			Employees.hooks.ordersChanged(player, d) -- 📦 Delivery: 보관함 상자 다시 놓기
		end
	end

	local function seatPlayer(player: Player, d: EmployeeData)
		local character = player.Character
		local humanoid = getHumanoid(player)
		if not (character and humanoid) or humanoid.Health <= 0 then
			return
		end
		local seat = d.desk.seat
		if humanoid.SeatPart == seat then
			return -- 이미 내 자리에 앉아 있어요
		end
		-- ⚠️ 의자에 앉은 채로 캐릭터를 순간이동하면, 붙어 있는 의자까지 같이 끌려가요!
		--    (아침마다 의자가 위로 떠오르던 버그) → 먼저 의자 고정을 풀어요
		if humanoid.SeatPart then
			for _, child in humanoid.SeatPart:GetChildren() do
				if child:IsA("Weld") and child.Name == "SeatWeld" then
					child:Destroy()
				end
			end
			humanoid.Sit = false
			task.wait(0.1)
		end
		if not seat.Occupant then
			seat.CFrame = d.desk.seatHome -- 혹시 밀려나 있던 의자도 제자리로
		end
		character:PivotTo(seat.CFrame + Vector3.new(0, 3, 0))
		task.wait(0.1)
		seat:Sit(humanoid)
	end

	---------------------------------------------------------------- 자리 배정 / 입장 / 퇴장
	local function assignDesk(player: Player)
		for _, index in DESK_PRIORITY do
			if not deskOwner[index] then
				deskOwner[index] = player
				coworkers.remove(index) -- 동료를 내보내고 그 자리에 앉아요
				office.desks[index].seat:SetAttribute("OwnerId", player.UserId) -- 🪑 [E] 앉기는 주인만
				return office.desks[index]
			end
		end
		return nil
	end

	local moveCompany: (player: Player, d: EmployeeData) -> boolean -- (아래 "회사 이동"에서 채워요)
	local function onPlayerAdded(player: Player)
		local profile, canSave = Profiles.load(player)
		if not player.Parent then
			return -- 불러오는 동안 나가 버림
		end
		-- 🤝 친밀도가 0~60점(❤️)에서 -100~+100점으로 바뀌었어요 → 예전 저장 값은 한 번만 환산
		if (profile :: any).friendVersion ~= 2 then
			for name, points in profile.friendship do
				profile.friendship[name] = SalaryConfig.friendMigrate(points)
			end
			local anyProfile = profile :: any
			anyProfile.friendVersion = 2
		end
		local desk = assignDesk(player)
		if not desk then
			remotes.Notify:FireClient(player, "사무실 자리가 꽉 찼어요!")
			return
		end
		local d: EmployeeData = {
			profile = profile,
			canSave = canSave,
			desk = desk,
			deskAction = "work",
			returnUntil = nil,
			state = "work",
			suspicion = 0,
			workSeconds = 0,
			combo = 1,
			lastReturnEnd = nil,
			nearMissUsed = true,
			toiletTime = 0,
			away = 0,
			awayWarned = false,
			leeWatch = 0,
			leeBribed = false,
			homeOffice = false,
			moving = false,
			leeCooldownUntil = 0,
			bossMood = 1,
			speed = 1,
			speedLog = {},
			nextDayFactors = {},
			ready = false,
			videoQ = nil,
			videoNext = 0,
			videoStreak = 0,
			petCooldown = 0,
			roofCaughtVisit = 0,
			incomeRate = 0,
			buffs = {},
			heldGift = nil,
			flowerDay = -1,
			bossMoodDay = 0,
			coffeeTime = 0,
			energyActive = false,
			activity = nil,
			heldSnack = nil,
			ramenToday = 0,
			fired = false,
			today = newDay(),
		}
		data[player] = d
		player:SetAttribute("DeskIndex", desk.index)

		-- 🧪 스튜디오 테스트용 용돈 (저장이 꺼져 있을 때만: 진짜 저장 데이터에 섞이지 않게)
		if RunService:IsStudio() and not canSave and SalaryConfig.TEST_MONEY > 0 then
			profile.money = math.max(profile.money, SalaryConfig.TEST_MONEY)
		end
		if RunService:IsStudio() and not canSave and (SalaryConfig.TEST_LEAVE or 0) > 0 then
			profile.leaveDays = math.max(profile.leaveDays or 0, SalaryConfig.TEST_LEAVE) -- 🧪 📅 연차 시험용
		end
		if RunService:IsStudio() and not canSave and (SalaryConfig.TEST_RANK or 0) > 0 then
			profile.rank = math.max(profile.rank, SalaryConfig.TEST_RANK)
			profile.xp = math.max(profile.xp, SalaryConfig.Ranks[profile.rank].xp)
		end

		-- 지난번에 퇴근 전에 나갔다면, 그때까지 번 돈을 정산해 줘요
		local unsettled = profile.unsettled or 0
		if unsettled > 0 then
			profile.money += unsettled
			profile.xp += unsettled
			profile.unsettled = 0
			task.delay(3, function()
				if player.Parent then
					remotes.Bonus:FireClient(player, "💾 지난번 조퇴 전까지 번 돈 정산!", unsettled)
				end
			end)
		end

		-- 첫 플레이어가 들어오면, 그 사람이 마지막으로 일한 다음 날부터 하루를 시작해요
		-- (나갔다 들어와도 다시 월요일이 되지 않게)
		if not dayCycle.started then
			dayCycle.started = true
			dayCycle.day = profile.stats.days
			task.defer(function()
				dayCycle:run() -- 다른 모듈도 모두 준비된 뒤에 하루 시작
			end)
		end
		do
			local ended = expireItems(d) -- ⏳ 쉬는 동안 기한이 끝난 물건 정리
			if #ended > 0 then
				task.delay(5, function()
					if player.Parent then
						remotes.Notify:FireClient(player, `⏳ 기한 끝: {table.concat(ended, ", ")}`)
					end
				end)
			end
		end
		publish(player, d)
		publishGuardGifts(player, d) -- 🎁 🎒 경비원 선물
		publishBag(player, d) -- 🎒 포장 커피 · 수면제
		publishSeeds(player, d) -- 🌱 🎒 씨앗
		publishPigeonSnacks(player, d) -- 🍪 🎒 비둘기 과자
		publishFlowers(player, d) -- 🌷 🎒 꽃씨 · 🧪 거름
		publishCollection(player, d)
		publishStocks(player, d)
		publishPlushies(player, d)
		buildDeskPlushies(d)
		buildDeskItems(d)
		if Employees.hooks.joined then
			Employees.hooks.joined(player, d) -- 🪑 내 자리 꾸미기 + 🏆 칭호
		end
		publishNotices(player, d) -- 🔔 알림함
		-- 🧪 스튜디오 택배 테스트: 저장이 꺼져 있을 때만, 어제 주문한 꾸미기 택배 하나를 넣어 둬요
		if RunService:IsStudio() and not canSave and SalaryConfig.TEST_DELIVERY then
			local testItem: string? = nil
			for _, slot in SalaryConfig.DecorSlots do
				for _, option in slot.options do
					if option.price > 0 and not profile.decorOwned[option.id] then
						testItem = option.id
						break
					end
				end
				if testItem then
					break
				end
			end
			if testItem then
				profile.orderSeq += 1
				table.insert(profile.orders, { id = profile.orderSeq, kind = "decor", itemId = testItem, day = profile.stats.days - 1 })
			end
		end
		arriveOrders(player, d) -- 🚚 쉬는 동안 도착한 택배

		-- 🏢 회사 확인: 이 서버 사무실과 내 직급의 회사가 다르면 알려 줘요
		local here = SalaryConfig.getCompany(office.companyId)
		local mine = SalaryConfig.companyForRank(profile.rank)
		-- 🏢 모르는 사람 서버에 배정됐는데 회사가 다르면 → 내 회사 서버로 보내 줘요 (친구를 따라온 경우는 그대로 같이 일해요)
		local rerouting = mine.id ~= here.id and Matchmaking.shouldRoute(player)
		if here.id == "nunchi" and not rerouting then
			unlockAchievement(player, d, "company_nunchi")
			publishCollection(player, d)
		end
		-- 📦 회사가 바뀌었으면 왜 바뀌었는지 안내 (내 회사 사무실에 왔을 때만)
		d.homeOffice = mine.id == here.id
		if mine.id == here.id then
			local last = profile.lastCompany
			local notice = nil
			if here.id == "nunchi" and last ~= "nunchi" then
				notice = "promoted"
			elseif here.id == "daechung" and last == "nunchi" then
				notice = "demoted"
			end
			profile.lastCompany = here.id
			if notice then
				task.delay(1, function()
					if player.Parent then
						remotes.CompanyNotice:FireClient(player, notice, Ranks[profile.rank].name)
					end
				end)
			end
		end
		if rerouting then
			task.delay(2, function()
				if player.Parent and data[player] == d and not moveCompany(player, d) then
					-- 이동이 안 되면 오늘은 여기서 일해요
					remotes.Notify:FireClient(player, `🏢 오늘은 {here.name} 사무실로 출근해요. (내 회사: {mine.name})`)
				end
			end)
		elseif mine.id ~= here.id then
			task.delay(4, function()
				if player.Parent then
					remotes.Notify:FireClient(player, `🏢 오늘은 같이 온 동료를 따라 {here.name} 사무실로 출근했어요. (내 회사: {mine.name})`)
				end
			end)
		end
		if not canSave then
			remotes.Notify:FireClient(player, "💾 지금은 저장 기능이 꺼져 있어요. (스튜디오라면 API 접근 설정 확인)")
		end

		-- ⚡ 민첩성: 새 캐릭터는 평소 걷는 속도(16)에 보너스를 곱해요 (최대 +10%)
		local function applyWalkSpeed(character: Model)
			local humanoid = character:FindFirstChildOfClass("Humanoid")
			if humanoid and math.abs(humanoid.WalkSpeed - 16) < 0.05 then
				humanoid.WalkSpeed = SalaryConfig.walkSpeed(player, 16)
			end
		end
		player.CharacterAdded:Connect(function(character)
			character:WaitForChild("HumanoidRootPart")
			task.wait(0.5)
			if character.Parent then
				applyWalkSpeed(character)
			end
			-- 자리에 앉혀 줘요. 단, 🚏 출근길 중이거나(다시 태어나서 칼출근 보너스를 받으면 안 돼요)
			-- 처음 들어온 캐릭터면(Arrival이 단지 버스 정류장으로 데려가요) 그냥 둬요.
			local first = not d.spawnedOnce
			d.spawnedOnce = true
			if dayCycle.phase ~= "offwork" and not d.commute and not (first and office.commuteSpawn) then
				seatPlayer(player, d)
			end
		end)
		if player.Character then
			applyWalkSpeed(player.Character)
			d.spawnedOnce = true
		end
		if player.Character and dayCycle.phase ~= "offwork" and not office.commuteSpawn then
			task.spawn(seatPlayer, player, d)
		end
	end


	Players.PlayerRemoving:Connect(function(player)
		local d = data[player]
		if d then
			endActivity(d)
			save(player, d)
			if Employees.hooks.left then
				Employees.hooks.left(player, d)
			end
			for _, folderName in { "Plushies", "Items" } do
				local folder = d.desk.model:FindFirstChild(folderName)
				if folder then
					folder:Destroy() -- 내 인형·물건도 같이 퇴근
				end
			end
			deskOwner[d.desk.index] = nil
			d.desk.seat:SetAttribute("OwnerId", nil)
			data[player] = nil
		end
	end)

	-- 서버가 꺼질 때 모두 저장
	game:BindToClose(function()
		for player, d in data do
			task.spawn(save, player, d)
		end
		-- 나가는 사람 저장이 끝날 때까지 서버가 꺼지지 않게 기다려요 (최대 25초)
		local waited = 0
		while pendingSaves > 0 and waited < 25 do
			waited += task.wait(0.5)
		end
	end)

	-- 자동 저장
	task.spawn(function()
		while true do
			task.wait(AUTOSAVE_SECONDS)
			for player, d in data do
				task.spawn(save, player, d)
			end
		end
	end)

	---------------------------------------------------------------- 행동 고르기
	remotes.SetAction.OnServerEvent:Connect(function(player, actionId)
		local d = data[player]
		if not allowAction(player) then
			return
		end
		if not d or d.fired or typeof(actionId) ~= "string" or not table.find(SalaryConfig.DeskActions, actionId) then
			return
		end
		if not isSeated(player, d) or dayCycle.phase == "offwork" then
			return
		end
		local info = States[actionId]
		if (info.unlockRank or 1) > d.profile.rank then
			remotes.Notify:FireClient(player, `🔒 {Ranks[info.unlockRank :: number].name}부터 할 수 있어요.`)
			return
		end
		if actionId == "snack" and not d.heldSnack then
			remotes.Notify:FireClient(player, "🍪 탕비실 간식 테이블에서 간식을 먼저 가져오세요!")
			return
		end
		if actionId == "video" and daily(d).meetingBanned then
			remotes.Notify:FireClient(player, "🎧 오늘은 회의에서 쫓겨났어요. 내일 다시 들어갈 수 있어요.")
			return
		end
		if actionId == "video" and not SalaryConfig.MEETING_OLD and d.deskAction ~= "video" then
			local used = daily(d).meetings
			if typeof(used) == "number" and used >= SalaryConfig.MEETING_DAILY then
				remotes.Notify:FireClient(player, `🎧 오늘 회의는 다 들어갔어요. (하루 {SalaryConfig.MEETING_DAILY}번)`)
				return
			end
		end
		if actionId == d.deskAction and not d.returnUntil then
			return
		end

		if actionId == "work" then
			-- 농땡이 → 일하기: 행동마다 복귀 시간이 걸려요 (에너지 드링크면 절반)
			local returnTime = (States[d.deskAction].returnTime or 0) * (if d.energyActive then 0.5 else 1)
				* (1 - upgradeValue(d, "chair")) -- 🪑 좋은 의자는 빨리 돌아와요
				* (1 - fitnessEffect(d, "return")) -- ⚡ 민첩성: 복귀 시간 짧게 (최대 -30%)
			if not d.returnUntil and Employees.simulationObserve then
				pcall(Employees.simulationObserve, "return_requested", {playerId = player.UserId,
					action = d.deskAction, expectedReturnSeconds = returnTime, caught = d.today.caught})
			end
			if d.returnUntil then
				return -- 이미 복귀 중
			elseif returnTime > 0 then
				d.returnUntil = os.clock() + returnTime
			else
				d.deskAction = "work"
				if d.state ~= "work" then
					d.lastReturnEnd = os.clock()
					d.nearMissUsed = false
				end
			end
		else
			d.returnUntil = nil
			d.deskAction = actionId
		end
	end)

	---------------------------------------------------------------- 매점
	---------------------------------------------------------------- 🎁 경비원 선물: 🏪 매점에서 사서 🎒에 보관
	remotes.BuyGuardGift.OnServerInvoke = function(player: Player, giftId: any): (boolean, string)
		if not allowBuy(player) then
			return false, "천천히 눌러 주세요."
		end
		local d = data[player]
		local gift = typeof(giftId) == "string" and SalaryConfig.getGuardBribe(giftId)
		if not d or not gift then
			return false, "알 수 없는 상품이에요."
		end
		local store = office.shops.store
		local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
		if store and (not root or not nearStore(root.Position)) then
			return false, ("🏪 " .. (office.storeName or "사내 매점") .. " 계산대 앞에서 사 주세요!")
		end
		if d.profile.money < gift.price then
			broke(player, nil)
			return false, "통장 잔고가 부족해요. 😢"
		end
		d.profile.money -= gift.price
		d.profile.guardGifts[gift.id] = (d.profile.guardGifts[gift.id] or 0) + 1
		publish(player, d)
		publishGuardGifts(player, d)
		task.spawn(save, player, d)
		return true, `{gift.emoji} {gift.name} 구매! → 🎒`
	end
	-- 🌱 씨앗: 🏪 매점에서 사서 🎒에 보관 → 옥상 화분에 심어요 (amount = 1 또는 5개 묶음)
	remotes.BuySeed.OnServerInvoke = function(player: Player, seedId: any, amount: any): (boolean, string)
		if not allowBuy(player) then
			return false, "천천히 눌러 주세요."
		end
		local d = data[player]
		local seed = typeof(seedId) == "string" and SalaryConfig.getSeed(seedId)
		if not d or not seed then
			return false, "알 수 없는 씨앗이에요."
		end
		local count = if amount == 5 then 5 else 1
		local store = office.shops.store
		local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
		if store and (not root or not nearStore(root.Position)) then
			return false, ("🏪 " .. (office.storeName or "사내 매점") .. " 계산대 앞에서 사 주세요!")
		end
		if seed.rank and d.profile.rank < seed.rank then
			return false, `🔒 {SalaryConfig.Ranks[seed.rank].name}부터 살 수 있는 씨앗이에요.`
		end
		local have = d.profile.seeds[seed.id] or 0
		if have + count > SalaryConfig.SEED_MAX then
			return false, `🎒 씨앗 주머니가 꽉 찼어요! (한 종류 {SalaryConfig.SEED_MAX}개까지)`
		end
		local cost = SalaryConfig.seedPrice(seed, d.profile.stats.days) * count
		if d.profile.money < cost then
			broke(player, nil)
			return false, "통장 잔고가 부족해요. 😢"
		end
		d.profile.money -= cost
		d.profile.seeds[seed.id] = have + count
		publish(player, d)
		publishSeeds(player, d)
		task.spawn(save, player, d)
		return true, `🌱 {seed.emoji} {seed.name} 씨앗 {count}개 구매! (-{cost}원)`
	end
	-- 🍪 비둘기 과자: 🏪 매점에서 사서 🎒에 보관 → 옥상 모이 통에서 뿌려요 (amount = 1 또는 5개 묶음)
	remotes.BuyPigeonSnack.OnServerInvoke = function(player: Player, snackId: any, amount: any): (boolean, string)
		if not allowBuy(player) then
			return false, "천천히 눌러 주세요."
		end
		local d = data[player]
		local snack = typeof(snackId) == "string" and SalaryConfig.getPigeonSnack(snackId)
		if not d or not snack then
			return false, "알 수 없는 과자예요."
		end
		local count = if amount == 5 then 5 else 1
		local store = office.shops.store
		local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
		if store and (not root or not nearStore(root.Position)) then
			return false, ("🏪 " .. (office.storeName or "사내 매점") .. " 계산대 앞에서 사 주세요!")
		end
		local have = d.profile.pigeonSnacks[snack.id] or 0
		if have + count > SalaryConfig.PIGEON_SNACK_MAX then
			return false, `🎒 과자 봉지가 꽉 찼어요! (한 종류 {SalaryConfig.PIGEON_SNACK_MAX}개까지)`
		end
		local cost = snack.price * count
		if d.profile.money < cost then
			broke(player, nil)
			return false, "통장 잔고가 부족해요. 😢"
		end
		d.profile.money -= cost
		d.profile.pigeonSnacks[snack.id] = have + count
		publish(player, d)
		publishPigeonSnacks(player, d)
		task.spawn(save, player, d)
		return true, `🐦 {snack.emoji} {snack.name} {count}개 구매! (-{cost}원)`
	end
	-- 🌷 꽃씨 / 🧪 거름: 🏪 매점에서 사서 🎒에 보관 → 눈치물산 공원 화단에서 써요 (amount = 1 또는 5개 묶음)
	remotes.BuyFlower.OnServerInvoke = function(player: Player, itemId: any, amount: any): (boolean, string)
		if not allowBuy(player) then
			return false, "천천히 눌러 주세요."
		end
		local d = data[player]
		local isFertilizer = itemId == "fertilizer"
		local flower = not isFertilizer and typeof(itemId) == "string" and SalaryConfig.getFlower(itemId)
		if not d or (not isFertilizer and not flower) then
			return false, "알 수 없는 상품이에요."
		end
		local count = if amount == 5 then 5 else 1
		local store = office.shops.store
		local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
		if store and (not root or not nearStore(root.Position)) then
			return false, ("🏪 " .. (office.storeName or "사내 매점") .. " 계산대 앞에서 사 주세요!")
		end
		local have = if isFertilizer then d.profile.fertilizer else (d.profile.flowerSeeds[flower.id] or 0)
		local maxCount = if isFertilizer then SalaryConfig.FERTILIZER_MAX else SalaryConfig.FLOWER_SEED_MAX
		if have + count > maxCount then
			return false, `🎒 가방이 꽉 찼어요! (한 종류 {maxCount}개까지)`
		end
		local cost = (if isFertilizer then SalaryConfig.FERTILIZER_PRICE else flower.price) * count
		if d.profile.money < cost then
			broke(player, nil)
			return false, "통장 잔고가 부족해요. 😢"
		end
		d.profile.money -= cost
		if isFertilizer then
			d.profile.fertilizer = have + count
		else
			d.profile.flowerSeeds[flower.id] = have + count
		end
		publish(player, d)
		publishFlowers(player, d)
		task.spawn(save, player, d)
		if isFertilizer then
			return true, `🧪 거름 {count}개 구매! (-{cost}원)`
		end
		return true, `🌷 {flower.emoji} {flower.name} 꽃씨 {count}개 구매! (-{cost}원)`
	end
	-- 경비원에게 줄 때 🎒에서 하나 꺼내요 (없으면 false)
	function Employees.useGuardGift(player: Player, giftId: string): boolean
		local d = data[player]
		local count = d and d.profile.guardGifts[giftId] or 0
		if not d or count <= 0 then
			return false
		end
		d.profile.guardGifts[giftId] = if count > 1 then count - 1 else nil
		publishGuardGifts(player, d)
		task.spawn(save, player, d)
		return true
	end

	remotes.BuyItem.OnServerInvoke = function(player: Player, itemId: any): (boolean, string)
		if not allowBuy(player) then
			return false, "천천히 눌러 주세요."
		end
		local d = data[player]
		local item = typeof(itemId) == "string" and SalaryConfig.getItem(itemId)
		if not d or not item then
			return false, "알 수 없는 상품이에요."
		end
		-- 🛡️ 이제 사무실의 🏪 사내 매점 계산대 앞에서만 살 수 있어요
		local store = office.shops.store
		local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
		if store and (not root or not nearStore(root.Position)) then
			return false, ("🏪 " .. (office.storeName or "사내 매점") .. " 계산대 앞에서 사 주세요!")
		end
		local renewing = not item.consumable and hasItem(d, item.id)
		if renewing and not item.days then
			return false, "이미 가지고 있어요."
		end
		if renewing and (itemDaysLeft(d, item.id) or 0) > (item.days :: number) then
			return false, "⏳ 기한이 아직 넉넉해요. 조금 쓰다가 연장해 주세요!"
		end
		if not renewing and item.requires and not hasItem(d, item.requires) then -- (연장은 이전 단계가 끝났어도 OK)
			local need = SalaryConfig.getItem(item.requires)
			return false, `{if need then need.emoji .. " " .. need.name else "이전 단계"}부터 먼저 사 주세요!`
		end
		if d.profile.money < item.price then
			broke(player, nil)
			return false, "통장 잔고가 부족해요. 😢"
		end
		d.profile.money -= item.price
		if item.consumable then
			d.profile.energy += 1
		else
			-- ⏳ 기한: 처음 사면 오늘부터 days일, 쓰는 중에 또 사면 그만큼 늘어나요
			local base = if renewing then d.profile.itemUntil[item.id] or d.profile.stats.days else d.profile.stats.days
			d.profile.items[item.id] = true
			d.profile.itemUntil[item.id] = if item.days then base + item.days else nil
			if renewing then
				publish(player, d)
				task.spawn(save, player, d)
				return true, `{item.emoji} {item.name} 기한 연장! (남은 기한 {itemDaysLeft(d, item.id)}일)`
			end
			d.profile.deskHidden[item.id] = nil
			if item.id == "dummy" and onDesk(d, "dummy_pro") then
				d.profile.deskHidden.dummy = true -- 마네킹이 앉아 있으면 인형은 서랍에
			end
			if item.id == "dummy_pro" then
				d.profile.deskHidden.dummy = true -- 의자 하나에 인형 하나: 옛 인형은 서랍으로
			end
		end
		publish(player, d)
		buildDeskItems(d)
		task.spawn(save, player, d)
		return true, if item.consumable
			then `{item.emoji} {item.name} 구매 완료! 🎒 소지품이나 ⚡ 버튼으로 마셔요.`
			else `{item.emoji} {item.name} 구매 완료! 내 책상 위에 놓였어요 (⏳ {item.days or 0}일 사용)`
	end

	remotes.UseEnergy.OnServerEvent:Connect(function(player)
		if not allowEnergy(player) then
			return
		end
		local d = data[player]
		if not d or d.energyActive or d.profile.energy <= 0 or dayCycle.phase == "offwork" then
			return
		end
		d.profile.energy -= 1
		d.energyActive = true
		remotes.Notify:FireClient(player, "⚡ 꿀꺽! 오늘 하루 복귀 속도 2배!")
	end)

	---------------------------------------------------------------- 📈 화장실 주식
	local market = StockMarket.start()

	remotes.TradeStock.OnServerInvoke = function(player: Player, stockId: any, quantity: any): (boolean, string)
		if not allowTrade(player) then
			return false, "천천히 주문해 주세요."
		end
		local d = data[player]
		local stock = typeof(stockId) == "string" and SalaryConfig.getStock(stockId)
		-- 숫자가 아니거나, NaN·무한대거나, 0이거나, 한 번에 너무 많이 사면 거절
		-- (팔 때는 "전부 팔기"가 큰 수를 보내요. 가진 만큼만 팔려서 괜찮아요)
		if
			not d
			or not stock
			or typeof(quantity) ~= "number"
			or quantity ~= quantity
			or math.abs(quantity) == math.huge
			or quantity == 0
			or quantity > MAX_TRADE
		then
			return false, "잘못된 주문이에요."
		end
		if not isOnToilet(player) then
			return false, "🚽 주식은 변기에 앉아서만 할 수 있어요!"
		end
		if d.fired or dayCycle.phase == "offwork" then
			return false, "지금은 장이 닫혔어요."
		end
		local price = market.price(stock.id) :: number
		local profile = d.profile
		local owned = profile.stocks[stock.id] or 0
		quantity = math.floor(quantity)

		if quantity > 0 then
			local cost = price * quantity
			if profile.money < cost then
				broke(player, cost)
				return false, `통장 잔고가 부족해요. (필요 {cost}원)`
			end
			profile.money -= cost
			profile.stocks[stock.id] = owned + quantity
			profile.stockCost[stock.id] = (profile.stockCost[stock.id] or 0) + cost
			publishStocks(player, d)
			publish(player, d)
			return true, `{stock.emoji} {stock.name} {quantity}주 매수! (-{cost}원)`
		else
			local sellCount = math.min(owned, -quantity)
			if sellCount <= 0 then
				return false, "팔 주식이 없어요."
			end
			local revenue = price * sellCount
			local averageCost = (profile.stockCost[stock.id] or 0) / owned
			local profit = revenue - averageCost * sellCount
			profile.money += revenue
			profile.stocks[stock.id] = owned - sellCount
			profile.stockCost[stock.id] = math.max(0, (profile.stockCost[stock.id] or 0) - averageCost * sellCount)
			if profile.stocks[stock.id] == 0 then
				profile.stocks[stock.id] = nil
				profile.stockCost[stock.id] = nil
			end
			profile.stats.stockProfit += profit
			d.today.stockProfit += profit
			if profile.stats.stockProfit >= 10000 then
				unlockAchievement(player, d, "stock_buffett")
				publishCollection(player, d)
			end
			publishStocks(player, d)
			publish(player, d)
			task.spawn(save, player, d)
			local sign = if profit >= 0 then "+" else ""
			return true, `{stock.emoji} {stock.name} {sellCount}주 매도! 손익 {sign}{math.floor(profit)}원`
		end
	end

	---------------------------------------------------------------- 🍪 간식
	local snacks = Snacks.start(office, function(player: Player, snack): boolean
		local d = data[player]
		if not d or d.fired or dayCycle.phase == "offwork" then
			return false
		end
		if d.heldSnack then
			remotes.Notify:FireClient(player, "🍪 간식은 한 번에 하나만!")
			return false
		end
		d.heldSnack = { id = snack.id, progress = 0 }
		remotes.Notify:FireClient(player, `{snack.emoji} {snack.name} 챙김! 자리에서 [8]`)
		return true
	end)

	local function finishSnack(player: Player, d: EmployeeData)
		local held = d.heldSnack
		local snack = held and SalaryConfig.getSnack(held.id)
		if not snack then
			return
		end
		d.heldSnack = nil
		d.deskAction = "work" -- 다 먹었으면 바로 일하는 척 (복귀 시간 없음)
		d.today.snackBonus += snack.bonus
		d.today.snacksEaten += 1
		remotes.Bonus:FireClient(player, `{snack.emoji} {snack.name} 완식!`, snack.bonus)
		if snack.id == "cake" then
			unlockAchievement(player, d, "cake_thief")
			publishCollection(player, d)
		elseif snack.street then
			unlockAchievement(player, d, "dessert_lover")
			publishCollection(player, d)
		elseif snack.id == "birthday" then
			unlockAchievement(player, d, "birthday_cake")
			publishCollection(player, d)
		end
	end

	---------------------------------------------------------------- 돌아다니며 하는 농땡이
	endActivity = function(d: EmployeeData)
		local activity = d.activity
		if activity and activity.kind == "chat" and activity.coworker then
			coworkers.setChatting(activity.coworker, false)
		end
		d.activity = nil
		d.chatToken = nil
	end

	local function canStartActivity(player: Player, d: EmployeeData?): boolean
		return d ~= nil and not d.fired and dayCycle.phase ~= "offwork" and not isSeated(player, d)
	end

	-- 📄 프린터에서 서류 들기
	local docsPrompt = Instance.new("ProximityPrompt")
	docsPrompt.ActionText = "서류 들기"
	docsPrompt.ObjectText = "📄 프린터"
	docsPrompt.RequiresLineOfSight = false
	docsPrompt.MaxActivationDistance = 7
	docsPrompt.Parent = office.printer
	docsPrompt.Triggered:Connect(function(player)
		if Employees.hooks.printer and Employees.hooks.printer(player) then
			remotes.Notify:FireClient(player, "🖨️ 지이잉… 출력 완료!")
			return -- 📋 긴급 프로젝트 출력 (서류 들기 대신)
		end
		local d = data[player]
		if not canStartActivity(player, d) then
			return
		end
		local employee = d :: EmployeeData
		endActivity(employee)
		employee.activity = { kind = "docs", untilTime = os.clock() + SalaryConfig.DOCS_SECONDS }
		remotes.Notify:FireClient(player, `📄 서류를 들었다! {SalaryConfig.DOCS_SECONDS}초 동안은 바빠 보여요.`)
	end)

	-- 🍜 탕비실 조리대에서 라면 끓이기
	local ramenPrompt = Instance.new("ProximityPrompt")
	ramenPrompt.ActionText = "라면 끓이기"
	ramenPrompt.ObjectText = "🍜 조리대"
	ramenPrompt.HoldDuration = 3
	ramenPrompt.RequiresLineOfSight = false
	ramenPrompt.MaxActivationDistance = 7
	ramenPrompt.Parent = office.pantryCounter
	ramenPrompt.Triggered:Connect(function(player)
		local d = data[player]
		if not canStartActivity(player, d) then
			return
		end
		local employee = d :: EmployeeData
		if employee.ramenToday >= SalaryConfig.RAMEN_PER_DAY then
			remotes.Notify:FireClient(player, "🍜 오늘 라면은 그만… 배불러요.")
			return
		end
		employee.ramenToday += 1
		endActivity(employee)
		employee.activity = { kind = "ramen", untilTime = os.clock() + SalaryConfig.RAMEN_SECONDS }
		remotes.Notify:FireClient(player, "🍜 후루룩! 냄새 때문에 부장님이 올 수도 있어요!")
	end)

	-- 💬 동료와 수다 (동료 NPC의 "수다 떨기"를 누르면 Coworkers가 여기로 알려 줘요)
	-- 주제를 하나 골라 동료 대사는 말풍선으로, 내 대사는 화면 아래로 주고받아요.
	-- 끝까지 하면 보너스 + 수다 도감 기록, 그리고 다음 주제로 이어져요.
	-- 🤝 친밀도: 점수 바꾸기 (❤️ 개수가 바뀌면 알려 줘요)
	local function friendPoints(d: EmployeeData, name: string): number
		return (d.profile.friendship or {})[name] or 0
	end
	local reviewApi: any = nil -- 📊 인사평가 (아래에서 만들어요)
	-- source: "chat" = 수다 (한 동료에게 하루 FRIEND_CHAT_DAILY점까지만 올라요) / "quiet" = 알림 없이 / 그 밖 = 그대로
	local function addFriendship(player: Player, d: EmployeeData, name: string, delta: number, source: string?): number
		local profile = d.profile :: any
		profile.friendship = profile.friendship or {}
		local before = friendPoints(d, name)
		if source == "chat" and delta > 0 then
			local today = daily(d)
			today.chatFriend = if typeof(today.chatFriend) == "table" then today.chatFriend else {}
			local room = SalaryConfig.FRIEND_CHAT_DAILY - (today.chatFriend[name] or 0)
			delta = math.clamp(delta, 0, math.max(0, room))
			today.chatFriend[name] = (today.chatFriend[name] or 0) + delta
		end
		local after = math.clamp(before + delta, SalaryConfig.FRIEND_MIN, SalaryConfig.FRIEND_MAX)
		if after == before then
			return 0
		end
		profile.friendship[name] = after
		if delta > 0 then
			profile.friendDay = if typeof(profile.friendDay) == "table" then profile.friendDay else {}
			profile.friendDay[name] = profile.stats.days -- (65점 이상은 사흘 넘게 안 챙기면 줄어요)
		end
		local oldLevel, newLevel = SalaryConfig.friendLevel(before), SalaryConfig.friendLevel(after)
		if source ~= "quiet" then
			local change = `{if after > before then "+" else ""}{after - before}`
			if newLevel > oldLevel then
				remotes.Notify:FireClient(player, `🤝 {name} 친밀도 {change} → {SalaryConfig.friendText(after)} · 새 혜택: {SalaryConfig.FRIEND_PERKS[newLevel]}`, 4)
			elseif newLevel < oldLevel then
				remotes.Notify:FireClient(player, `💔 {name} 친밀도 {change} → {SalaryConfig.friendText(after)} · 혜택이 하나 사라졌어요`, 4)
			elseif before > SalaryConfig.FRIEND_HOSTILE and after <= SalaryConfig.FRIEND_HOSTILE then
				remotes.Notify:FireClient(player, `💢 {name} 친밀도 {SalaryConfig.friendText(after)} · 이제 나를 견제해요 (고자질 주의)`, 4)
			elseif source == "decay" then
				remotes.Notify:FireClient(player, `🤝 {name}과(와) 요즘 뜸했어요. 친밀도 {change} → {SalaryConfig.friendText(after)}`, 3)
			end
		end
		if newLevel >= #SalaryConfig.FRIEND_LEVELS then
			unlockAchievement(player, d, "bestie")
		end
		publishCollection(player, d)
		if reviewApi then
			reviewApi.publish(player) -- (동료평가 점수가 친밀도에서 나와요)
		end
		return after - before
	end

	-- 💬 동료와 수다 (동료 NPC의 "수다 떨기"를 누르면 Coworkers가 여기로 알려 줘요)
	-- 주제를 하나 골라 동료 대사는 말풍선으로, 내 대사는 화면 아래로 주고받아요.
	-- 🗣️ 맞장구 고르기가 나오면 화면에 보기 3개 (좋은 대답 = 보너스↑·친밀도↑ / 무난 = 그대로 / 눈치 없는 대답 = 삐져서 수다 끝)
	-- 끝까지 하면 보너스 + 수다 도감 기록, 그리고 다음 주제로 이어져요.
	local chatReactCounter = 0
	local function runConversation(player: Player, d: EmployeeData, coworker)
		local token = {}
		d.chatToken = token
		local function stillChatting(): boolean
			local activity = d.activity
			return d.chatToken == token
				and data[player] == d
				and activity ~= nil
				and activity.kind == "chat"
				and activity.coworker == coworker
				and not coworker.removed
		end
		-- 💬 대사는 머리 위 말풍선 + 화면의 수다 창에 함께 보여요 (말풍선만으론 잘 안 보여서)
		local function chatLine(kind: string, text: string)
			remotes.ChatLine:FireClient(player, kind, coworker.name, text)
		end
		local function themSay(text: string, seconds: number)
			Npc.say(coworker.model, text, seconds)
			chatLine("them", text)
		end
		local function closeReact()
			if d.chatReact then
				d.chatReact = nil
				remotes.ChatReact:FireClient(player, 0)
			end
		end

		-- 🗣️ 맞장구 하나: "good" / "neutral" / "bad" / "timeout" / nil(수다가 끝났어요)
		local function askReaction(reaction): string?
			chatReactCounter += 1
			local id = chatReactCounter
			-- 보기 순서를 섞어요 (order[화면 번호] = 원래 번호)
			local order = {}
			for i = 1, #reaction.react do
				order[i] = i
			end
			for i = #order, 2, -1 do
				local j = math.random(1, i)
				order[i], order[j] = order[j], order[i]
			end
			local options = {}
			for i, original in order do
				options[i] = reaction.react[original]
			end
			local seconds = SalaryConfig.CHAT_REACT_SECONDS
			d.chatReact = { id = id, deadline = os.clock() + seconds, order = order }
			remotes.ChatReact:FireClient(player, id, coworker.name, options, seconds)
			while true do
				task.wait(0.1)
				local current = d.chatReact
				if not stillChatting() or current == nil or current.id ~= id then
					if current and current.id == id then
						closeReact()
					else
						remotes.ChatReact:FireClient(player, 0)
					end
					return nil
				end
				if current.choice then
					d.chatReact = nil
					local original = order[current.choice]
					chatLine("me", reaction.react[original])
					return if original == reaction.good then "good" elseif original == reaction.bad then "bad" else "neutral"
				end
				if os.clock() > current.deadline + 0.3 then
					closeReact()
					return "timeout"
				end
			end
		end

		-- 💬 맞장구를 CHAT_REACTS_PER_DAY번 하면 그 주제까지 마치고 "오늘 대화 끝" (같은 동료와는 하루 한 번)
		local reactionsAsked = 0
		while stillChatting() do
			if not d.chatRecent then
				d.chatRecent = {}
			end
			local recent = d.chatRecent :: { string }
			local topic = ChatTopics.pick(coworker.name, d.profile.collection, recent)
			table.insert(recent, topic.id)
			if #recent > 25 then
				table.remove(recent, 1)
			end
			local goodCount = 0
			for _, line in topic.lines do
				if not stillChatting() then
					return
				end
				if ChatTopics.isReaction(line) then
					reactionsAsked += 1
					local result = askReaction(line)
					if result == nil then
						return -- 들키거나 멀어지거나 동료가 떠나서 수다가 끝났어요 (창은 닫혔어요)
					elseif result == "good" then
						goodCount += 1
						themSay(line.yay or pick(ChatTopics.GoodReplies), SalaryConfig.CHAT_LINE_SECONDS)
						chatLine("sys", `🗣️ 찰떡 맞장구! 보너스 +{SalaryConfig.CHAT_REACT_BONUS}원`)
						addFriendship(player, d, coworker.name, SalaryConfig.FRIEND_GOOD, "chat") -- (❤️가 늘면 그 알림이 위 알림을 덮어요)
					elseif result == "bad" then
						-- 😤 눈치 없는 대답 → 동료가 삐져서 수다 끝 (이번 주제 보너스 없음)
						themSay(line.sulk or pick(ChatTopics.SulkLines), 3)
						Npc.setStatus(coworker.model, "😤")
						addFriendship(player, d, coworker.name, -SalaryConfig.FRIEND_BAD, "quiet")
						remotes.Notify:FireClient(player, `😤 {coworker.name} 삐짐! 수다 끝 · 친밀도 -{SalaryConfig.FRIEND_BAD}`, 3)
						chatLine("end", `😤 {coworker.name}이(가) 삐졌어요… 오늘 대화 끝`)
						task.wait(1.5)
						if stillChatting() then
							endActivity(d)
						end
						return
					elseif result == "timeout" then
						themSay(pick(ChatTopics.TimeoutLines), SalaryConfig.CHAT_LINE_SECONDS)
					end
					-- (무난한 대답은 그냥 다음 줄로)
				elseif ChatTopics.isPlayerLine(line) then
					chatLine("me", ChatTopics.stripPlayer(line))
				else
					themSay(line, SalaryConfig.CHAT_LINE_SECONDS)
				end
				task.wait(SalaryConfig.CHAT_LINE_SECONDS)
			end
			if not stillChatting() then
				return
			end

			-- 주제 하나 완주! (❤️ 하나마다 +10%, 좋은 맞장구마다 +)
			local level = SalaryConfig.friendLevel(friendPoints(d, coworker.name))
			local bonus = math.floor((SalaryConfig.CHAT_TOPIC_BONUS + goodCount * SalaryConfig.CHAT_REACT_BONUS) * (1 + level * SalaryConfig.FRIEND_BONUS_PER_LEVEL))
			d.today.chatBonus += bonus
			d.today.chatTopics += 1
			unlock(player, d, `chat_{topic.id}`, "💬", topic.title) -- 처음 들은 주제면 "도감 등록!" 알림
			local collected = 0
			for entryId in d.profile.collection do
				if string.sub(entryId, 1, 5) == "chat_" then
					collected += 1
				end
			end
			if collected >= SalaryConfig.CHATTERBOX_TOPICS then
				unlockAchievement(player, d, "chatterbox")
			end
			addFriendship(player, d, coworker.name, SalaryConfig.FRIEND_TOPIC, "chat") -- (안에서 도감도 다시 보내요)
			remotes.Bonus:FireClient(player, `💬 수다 성공! "{topic.title}"`, bonus)
			chatLine("sys", `💬 수다 성공! "{topic.title}" +{bonus}원`)
			task.wait(1.5)
			if reactionsAsked >= SalaryConfig.CHAT_REACTS_PER_DAY and stillChatting() then
				chatLine("end", pick({ "오늘 대화 끝! 👋 내일 또 수다 떨어요~", "아 벌써 시간이…! 오늘은 여기까지 👋", "재밌었어요! 내일 또 얘기해요 👋" }))
				endActivity(d)
				return
			end
		end
	end

	local function startChat(player: Player, coworker)
		local d = data[player]
		if not canStartActivity(player, d) then
			return
		end
		if not coworker.atDesk or coworker.chatting or coworker.borrowed then
			return -- (걸어 다니는 중·다른 사람과 수다 중에는 수다를 시작하지 않아요)
		end
		local employee = d :: EmployeeData
		-- 💬 같은 동료와는 하루 한 번만 (내 근무일 기준, 다시 들어와도 그대로)
		local today = daily(employee)
		today.chatWith = today.chatWith or {}
		if today.chatWith[coworker.name] then
			remotes.Notify:FireClient(player, `💬 {coworker.name}와(과)는 오늘 이미 수다 떨었어요`)
			return
		end
		today.chatWith[coworker.name] = true
		endActivity(employee)
		employee.activity = { kind = "chat", coworker = coworker }
		coworkers.setChatting(coworker, true)
		remotes.Notify:FireClient(player, `💬 {coworker.name} 수다 시작! (친밀도 {SalaryConfig.friendText(friendPoints(employee, coworker.name))})`, SalaryConfig.CHAT_LINE_SECONDS)
		task.spawn(runConversation, player, employee, coworker)
	end
	Employees.startChat = startChat

	---------------------------------------------------------------- 📚 자격증 시험
	local function examQuestion(exam): any
		local q = exam.questions[exam.current]
		return {
			text = q.text,
			choices = q.choices,
			number = exam.current,
			total = #exam.questions,
			deadline = exam.deadline,
			right = exam.right,
		}
	end
	remotes.CertExam.OnServerInvoke = function(player: Player, action: any, value: any)
		local d = data[player]
		if not d or not allowBuy(player) then
			return { ok = false, message = "천천히!" }
		end
		if action == "start" then
			local cert = SalaryConfig.getCertificate(if typeof(value) == "string" then value else "")
			if not cert then
				return { ok = false, message = "없는 자격증이에요." }
			end
			if hasCert(d, cert.id) then
				return { ok = false, message = "이미 딴 자격증이에요! ✅" }
			end
			if d.profile.rank < cert.rank then
				return { ok = false, message = `🔒 {Ranks[cert.rank].name}부터 응시할 수 있어요.` }
			end
			if d.exam and d.exam.certId == cert.id then
				-- 창이 닫혀도 보던 시험은 이어서 (응시료를 또 내지 않아요)
				if workspace:GetServerTimeNow() > d.exam.deadline then
					d.exam.deadline = workspace:GetServerTimeNow() + SalaryConfig.CERT_TIME -- (창을 닫았다 열어 시간을 늘리진 못해요)
				end
				return { ok = true, question = examQuestion(d.exam) }
			end
			if d.fired then
				return { ok = false, message = "지금은 응시할 수 없어요." }
			end
			if daily(d).exam then
				return { ok = false, message = "📚 시험은 하루 한 번! 내일 다시 도전해요." }
			end
			if d.profile.money < cert.price then
				broke(player, cert.price)
				return { ok = false, message = `통장 잔고가 부족해요. 😢 (응시료 {cert.price}원)` }
			end
			d.profile.money -= cert.price
			daily(d).exam = true
			-- 퀴즈 문제은행에서 서로 다른 문제 뽑기 (보기 순서는 섞어요)
			local pool = {}
			for i = 1, #SalaryConfig.QuizQuestions do
				table.insert(pool, i)
			end
			local questions = {}
			for _ = 1, SalaryConfig.CERT_QUESTIONS do
				local index = table.remove(pool, math.random(1, #pool))
				local source = SalaryConfig.QuizQuestions[index]
				local order = {}
				for k = 1, #source.choices do
					table.insert(order, k)
				end
				for k = #order, 2, -1 do
					local j = math.random(1, k)
					order[k], order[j] = order[j], order[k]
				end
				local choices, correct = {}, 1
				for slot, original in order do
					choices[slot] = source.choices[original]
					if original == source.answer then
						correct = slot
					end
				end
				table.insert(questions, { text = source.q, choices = choices, correct = correct })
			end
			d.exam = { certId = cert.id, questions = questions, current = 1, right = 0, deadline = workspace:GetServerTimeNow() + SalaryConfig.CERT_TIME }
			publish(player, d)
			task.spawn(save, player, d)
			return { ok = true, question = examQuestion(d.exam) }
		elseif action == "answer" then
			local exam = d.exam
			if not exam then
				return { ok = false, message = "진행 중인 시험이 없어요." }
			end
			local q = exam.questions[exam.current]
			local inTime = workspace:GetServerTimeNow() <= exam.deadline + 1
			local correct = inTime and value == q.correct
			if correct then
				exam.right += 1
			end
			local reply = { ok = true, correct = correct, timeout = not inTime, answer = q.choices[q.correct] }
			exam.current += 1
			if exam.current > #exam.questions then
				-- 채점!
				d.exam = nil
				local cert = SalaryConfig.getCertificate(exam.certId)
				reply.done = true
				reply.right = exam.right
				reply.passed = exam.right >= SalaryConfig.CERT_PASS
				if reply.passed and cert then
					d.profile.certs[cert.id] = true
					d.profile.xp += cert.xp
					reply.xp = cert.xp
					reply.perk = cert.perk
					unlockAchievement(player, d, "cert_first")
					local all = true
					for _, c in SalaryConfig.Certificates do
						if not d.profile.certs[c.id] then
							all = false
						end
					end
					if all then
						unlockAchievement(player, d, "cert_all")
					end
					publishCollection(player, d)
					for _, other in Players:GetPlayers() do
						remotes.Notify:FireClient(other, `📚 {player.DisplayName} 님이 {cert.emoji} {cert.name} 합격!`)
					end
				end
				publish(player, d)
				task.spawn(save, player, d)
			else
				exam.deadline = workspace:GetServerTimeNow() + SalaryConfig.CERT_TIME
				reply.question = examQuestion(exam)
			end
			return reply
		end
		return { ok = false, message = "잘못된 요청이에요." }
	end

	---------------------------------------------------------------- 🎟️ 특수 쿠폰 (사자마자 바로 써요)
	local tripToken = 0
	local sleepDay, sleepToken = -1, 0 -- 😴 수면제 커피 (서버 전체가 하루 한 번)
	remotes.BuyCoupon.OnServerInvoke = function(player: Player, couponId: any)
		local d = data[player]
		if not allowBuy(player) then
			return { ok = false, message = "천천히!" }
		end
		local coupon = d and SalaryConfig.getCoupon(if typeof(couponId) == "string" then couponId else "")
		if not d or not coupon or d.fired then
			return { ok = false, message = "지금은 쓸 수 없어요." }
		end
		if d.profile.rank < (coupon.minRank or 1) then
			return { ok = false, message = `🔒 {Ranks[coupon.minRank].name}부터 살 수 있어요.` }
		end
		if d.profile.money < coupon.price then
			broke(player, coupon.price)
			return { ok = false, message = `통장 잔고가 부족해요. 😢 ({coupon.price}원 필요)` }
		end
		local message = ""
		if coupon.id == "pardon" then
			if d.profile.warnings <= 0 then
				return { ok = false, message = "📜 지울 경고가 없어요!" }
			end
			if daily(d).pardon then
				return { ok = false, message = "📜 시말서 면제권은 하루 1장만!" }
			end
			daily(d).pardon = true
			d.profile.warnings -= 1
			message = `📜 경고 -1! (남은 경고 {d.profile.warnings}/{SalaryConfig.MAX_WARNINGS})`
		elseif coupon.id == "trip" then
			if dayCycle.phase ~= "work" or not boss.active then
				return { ok = false, message = "✈️ 부장님이 지금 사무실에 없어요." }
			end
			boss:goTrip() -- ✈️ 그날 퇴근까지 돌아오지 않아요 (boss.awayToday)
			unlockAchievement(player, d, "coupon_trip")
			publishCollection(player, d)
			for other in data do
				remotes.Notify:FireClient(other, `✈️ {player.DisplayName} 님 덕분에 부장님이 오늘 하루 종일 출장! 퇴근까지 사무실에 없어요~ (경비원은 조심)`, 4)
			end
			message = "✈️ 부장님 출장 출발! 오늘은 안 돌아와요"
		elseif coupon.id == "halfday" then
			if dayCycle.phase == "offwork" then
				return { ok = false, message = "🏖️ 벌써 퇴근 시간이에요." }
			end
			if daily(d).halfday then
				return { ok = false, message = "🏖️ 오늘은 이미 반차 중이에요." }
			end
			daily(d).halfday = true
			d.suspicionDanger = false -- (반차로 의심도가 0이 된 건 "아슬아슬 탈출"이 아니에요)
			d.nearMissUsed = true
			d.photoAimUntil = nil
			d.workSeconds = math.max(d.workSeconds, quotaOf(d)) -- 업무 할당량은 채운 걸로
			d.suspicion = 0
			unlockAchievement(player, d, "coupon_halfday")
			publishCollection(player, d)
			message = "🏖️ 반차 시작! 오늘 남은 시간은 마음껏 (농땡이 수입은 없어요)"
		elseif coupon.id == "coffee_pass" then
			if daily(d).coffee then
				return { ok = false, message = "☕ 오늘 정기권은 이미 있어요." }
			end
			daily(d).coffee = true -- (퇴근 후에 사면 다음 근무일에 적용돼요)
			message = "☕ 커피 정기권! 오늘 이과장은 몇 번이든 눈감아 줘요"
		end
		d.profile.money -= coupon.price
		publish(player, d)
		task.spawn(save, player, d)
		return { ok = true, message = message }
	end

	---------------------------------------------------------------- 🖥️ 책상 장비 업그레이드 (🛒 쇼핑몰에서 주문 → 다음 날 📦 택배로 와요)
	-- 📦 택배를 뜯으면 한 단계 올라가요 → 화면에 보여 줄 이름
	local function grantUpgrade(player: Player, d: EmployeeData, upgradeId: string): string?
		local upgrade = SalaryConfig.getDeskUpgrade(upgradeId)
		if not upgrade then
			return nil
		end
		local level = math.min(#upgrade.levels, (d.profile.deskUpgrades[upgrade.id] or 0) + 1)
		d.profile.deskUpgrades[upgrade.id] = level
		unlockAchievement(player, d, "upgrade_first")
		local maxed = true
		for _, u in SalaryConfig.DeskUpgrades do
			if (d.profile.deskUpgrades[u.id] or 0) < #u.levels then
				maxed = false
			end
		end
		if maxed then
			unlockAchievement(player, d, "upgrade_max")
		end
		publishCollection(player, d)
		publish(player, d)
		return `⚙️ {upgrade.emoji} {upgrade.name} {level}단계`
	end

	remotes.DeskUpgrade.OnServerInvoke = function(player: Player, upgradeId: any)
		local d = data[player]
		if not allowBuy(player) then
			return { ok = false, message = "천천히!" }
		end
		local upgrade = d and SalaryConfig.getDeskUpgrade(if typeof(upgradeId) == "string" then upgradeId else "")
		if not d or not upgrade then
			return { ok = false, message = "없는 장비예요." }
		end
		-- 🚚 배송 중인 단계까지 쳐서 다음 단계를 정해요
		local pending = orderCount(d, "upgrade", upgrade.id)
		local level = (d.profile.deskUpgrades[upgrade.id] or 0) + pending
		local nextLevel = upgrade.levels[level + 1]
		if not nextLevel then
			return { ok = false, message = if pending > 0 then "🚚 마지막 단계가 배송 중이에요!" else "이미 최고 단계예요! 🏆" }
		end
		local ok, message = placeOrder(player, d, "upgrade", upgrade.id, nextLevel.price, `{upgrade.emoji} {upgrade.name} {level + 1}단계`)
		return { ok = ok, message = message }
	end

	---------------------------------------------------------------- 🕶️ [E] 말 걸기 → "감사팀이죠?"
	coworkers.onAccuse = function(player: Player, coworker)
		local d = data[player]
		if not d or d.fired or not events:is("audit") or events.auditRevealed then
			return
		end
		if (d.today.accuseWrong or 0) >= SalaryConfig.AUDIT_WRONG_MAX then
			remotes.Notify:FireClient(player, "🙊 오늘은 더 의심했다간 사내 평판이 바닥나요… (내일 다시)")
			return
		end
		if events:isDisguisedAuditor(coworker) then
			-- 🎉 정답! 감사 끝 + 모두의 사진 폐기 + 보너스
			events:revealAuditor(player)
			d.today.eventBonus += SalaryConfig.AUDIT_REVEAL_BONUS
			remotes.Bonus:FireClient(player, "🕶️ 감사관 색출!", SalaryConfig.AUDIT_REVEAL_BONUS)
			unlockAchievement(player, d, "audit_reveal")
			adjustSpeed(player, d, "auditReveal")
			publishCollection(player, d)
			for other, od in data do
				od.today.photos = 0
				od.today.emptyPhotos = 0
				od.photoAimUntil = nil
				remotes.AuditPhoto:FireClient(other, "reveal", 0)
			end
		else
			-- 😠 엉뚱한 사람을 의심했어요
			d.today.accuseWrong = (d.today.accuseWrong or 0) + 1
			d.suspicion = math.min(99, d.suspicion + SalaryConfig.AUDIT_WRONG_SUSPICION)
			adjustSpeed(player, d, "accuseWrong")
			Npc.say(coworker.model, pick({ "네? 저 그냥 일하는 사람인데요…😠", "감사팀이요? 제가요? 하…", "저 이 회사 7년 차예요." }), 3)
			local left = SalaryConfig.AUDIT_WRONG_MAX - d.today.accuseWrong
			remotes.AuditPhoto:FireClient(player, "wrong", left)
		end
		publish(player, d)
	end

	---------------------------------------------------------------- 적발과 해고
	local function fire(player: Player, d: EmployeeData)
		d.fired = true
		d.state = "fired"
		updateBubble(player, "fired")
		local profile = d.profile
		profile.stats.fired += 1
		-- 해고: 통장 0원 + 직급 한 단계 강등
		profile.money = 0
		if leaveUpcoming(d) then
			profile.leaveBooked = 0 -- 📅 잡아 둔 휴가는 취소 (연차는 돌려줘요)
			profile.leaveDays = math.min(SalaryConfig.LEAVE_MAX, (profile.leaveDays or 0) + 1)
		end
		profile.rank = math.max(1, profile.rank - 1)
		profile.xp = Ranks[profile.rank].xp
		profile.warnings = 0
		d.today.settled = true -- 해고되면 오늘 번 돈은 없어요
		unlockAchievement(player, d, "fired")
		publishCollection(player, d)
		task.spawn(save, player, d)
	end

	-- noScold: 사무실 부장님이 혼내러 걸어오지 않아요 (엘리베이터·옥상처럼 다른 곳에서 걸렸을 때)
	local function caught(player: Player, d: EmployeeData, customLine: string?, noScold: boolean?)
		adjustSpeed(player, d, "caught")
		d.profile.warnings += 1
		d.profile.stats.caught += 1
		d.today.caught += 1
		d.combo = 1
		d.suspicion = 0
		d.suspicionDanger = false -- 걸렸으니 탈출 아님
		local wasEating = d.state == "snack" or (d.state == "returning" and d.deskAction == "snack")
		if wasEating and d.heldSnack then
			d.heldSnack = nil
			remotes.Notify:FireClient(player, "🍪 간식을 압수당했다…")
		end
		if Employees.hooks.caught then
			Employees.hooks.caught(player) -- 📋 긴급 프로젝트 중이면 실패
		end
		d.deskAction = "work"
		d.returnUntil = nil
		-- 자리 비움 시간도 처음부터 (안 그러면 화장실에서 연달아 적발돼 바로 해고돼요)
		d.toiletTime, d.coffeeTime = 0, 0
		d.away, d.awayWarned = 0, false
		local humanoid = getHumanoid(player)
		if humanoid and humanoid.SeatPart and isOnToilet(player) then
			-- 부장님이 화장실 문을 두드려요: 변기에서 일으켜 세워요
			for _, child in humanoid.SeatPart:GetChildren() do
				if child:IsA("Weld") and child.Name == "SeatWeld" then
					child:Destroy()
				end
			end
			humanoid.Sit = false
		end
		endActivity(d)
		unlockAchievement(player, d, "caught")
		publishCollection(player, d)
		local line = customLine or pick(SalaryConfig.BossLines.caught)
		if player.Character and not noScold then
			boss:scold(player.Character, line)
		end

		if d.profile.warnings >= SalaryConfig.MAX_WARNINGS then
			fire(player, d)
			remotes.Fired:FireClient(player, line, Ranks[d.profile.rank].name)
		else
			remotes.Caught:FireClient(player, line, d.profile.warnings)
		end
	end

	-- 👮 경비원 보고로 적발된 뒤: GUARD_CATCH_CALM초는 0, 그 뒤 GUARD_CATCH_RAMP초 동안 0.3 → 1.0
	local function guardCalm(d: EmployeeData, now: number): number
		local from = d.guardCalmFrom
		if not from then
			return 1
		end
		local elapsed = now - from
		if elapsed < SalaryConfig.GUARD_CATCH_CALM then
			return 0
		end
		local ramp = (elapsed - SalaryConfig.GUARD_CATCH_CALM) / SalaryConfig.GUARD_CATCH_RAMP
		if ramp >= 1 then
			d.guardCalmFrom = nil
			return 1
		end
		return 0.3 + 0.7 * ramp
	end

	-- 🚨 의심도 100: 사무실 안이면 부장님이 직접, 사무실 밖(옥상·공원·거리)이면 👮 경비원이 📻 무전으로 보고해요
	--   (부장님은 사무실을 떠나지 않아요)
	local function guardOrBossCatch(player: Player, d: EmployeeData, root: BasePart)
		if office.insideOffice(root.Position) then
			caught(player, d)
			return
		end
		local onRoof = Employees.hooks.onRoof ~= nil and Employees.hooks.onRoof(root.Position)
		local where = if onRoof then "옥상" else "밖"
		if boss.active and boss.model.Parent then
			boss:say(`(📻 무전) 뭐? {player.DisplayName} 씨가 {where}에서 놀고 있다고?!`, 4)
		end
		caught(player, d, `📻 경비원 보고: "{where}에서 근무 시간에 놀고 있었습니다!" → 부장님: "당장 자리로 와!!"`, true)
		-- 😮‍💨 연달아 또 걸리지 않게: 한동안은 경비원 의심도가 안 오르고, 그 뒤 천천히 다시 올라가요
		d.guardCalmFrom = os.clock()
	end

	---------------------------------------------------------------- 소음 (부장이 조사하러 올 곳)
	-- 👔 부장님이 이번엔 누구를 확인하러 갈까?
	--   소음(자기·라면 등) + 🕵️ 농땡이로 돈 버는 중이면 확률이 더 붙고, 오래 할수록 계속 올라가요
	boss.noiseSource = function(): (Vector3?, number)
		local loudest, chance = nil, 0
		local now = os.clock()
		for player, d in data do
			if d.fired or daily(d).halfday then
				continue -- (해고·🏖️ 반차 중인 사람은 확인하러 가지 않아요)
			end
			local noise = States[d.state].noise or 0
			if d.slackSince then
				local slackFor = now - d.slackSince
				noise += SalaryConfig.BOSS_SLACK_WATCH + slackFor * SalaryConfig.BOSS_SLACK_RAMP
			end
			noise = math.min(noise, SalaryConfig.BOSS_SLACK_MAX)
			if d.state == "phone" then
				noise *= SalaryConfig.PHONE_GAME_WATCH -- 📱 폰 게임 중엔 부장님이 잘 안 와요
			end
			if d.slackSince and now - d.slackSince >= SalaryConfig.SLACK_FORCE_VISIT and (d.state ~= "video" or SalaryConfig.MEETING_OLD) then
				noise = 1 -- 🤨 너무 오래 안 보였어요: 이번엔 반드시 확인하러 와요
			end
			if noise > chance then
				local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
				local seated = isSeated(player, d)
				local target: Vector3? = nil
				if seated or not root then
					target = d.desk.behind -- 자리에서 딴짓: 등 뒤로 와서 모니터를 봐요
				elseif office.insideOffice(root.Position) then
					target = root.Position + Vector3.new(0, -3, 0) -- 사무실 안(탕비실·화장실·회의실…): 그 자리로
				end
				-- (옥상·거리처럼 사무실 밖은 사무실 부장님이 못 따라가요)
				if target then
					loudest = target
					chance = noise
				end
			end
		end
		return loudest, chance
	end

	---------------------------------------------------------------- 🎧 화상회의 질문 대답
	videoFail = function(player: Player, d: EmployeeData, message: string)
		d.videoQ = nil
		d.videoStreak = 0
		d.videoNext = os.clock() + math.random(SalaryConfig.VIDEO_GAP[1], SalaryConfig.VIDEO_GAP[2])
		d.suspicion += SalaryConfig.VIDEO_FAIL
		adjustSpeed(player, d, "videoFail")
		remotes.VideoQuestion:FireClient(player, 0)
		remotes.Notify:FireClient(player, message .. ` (의심도 +{SalaryConfig.VIDEO_FAIL}, 부장님이 와요!)`)
		boss:callTo(d.desk.behind)
	end

	-- 🗣️ 맞장구 대답 (runConversation이 기다리고 있다가 처리해요)
	remotes.ChatReactAnswer.OnServerEvent:Connect(function(player, id, choice)
		local d = data[player]
		local react = d and d.chatReact
		if not react or react.id ~= id or react.choice ~= nil then
			return
		end
		if typeof(choice) ~= "number" or choice ~= math.floor(choice) or not react.order[choice] then
			return
		end
		if os.clock() > react.deadline + 0.3 then
			return -- 시간 초과 (조금은 봐줘요: 통신 지연)
		end
		react.choice = choice
	end)

	remotes.VideoAnswer.OnServerEvent:Connect(function(player, id, choice)
		local d = data[player]
		if not d or not d.videoQ or d.videoQ.id ~= id or typeof(choice) ~= "number" then
			return
		end
		if os.clock() > d.videoQ.deadline then
			return -- 시간 초과는 틱에서 처리
		end
		if choice == d.videoQ.correct then
			d.videoQ = nil
			d.videoStreak += 1
			d.videoNext = os.clock() + math.random(SalaryConfig.VIDEO_GAP[1], SalaryConfig.VIDEO_GAP[2])
			local videoBonus = math.floor(SalaryConfig.VIDEO_BONUS * (if hasCert(d, "toeic") then 1.5 else 1)) -- 🌍 토익: ×1.5
			d.today.eventBonus += videoBonus
			remotes.Bonus:FireClient(player, if hasCert(d, "toeic") then "🎧 유창한 영어 대답!" else "🎧 그럴듯한 대답!", videoBonus)
			if d.videoStreak >= 5 then
				unlockAchievement(player, d, "video_pro")
				publishCollection(player, d)
			end
		else
			videoFail(player, d, `😱 "{player.DisplayName} 씨… 지금 뭐라고요?"`)
		end
	end)

	---------------------------------------------------------------- 매 틱 계산
	local function tick(player: Player, d: EmployeeData, dt: number)
		local character = player.Character
		local root = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
		if d.fired or not (character and root) then
			return
		end
		local now = os.clock()

		-- 0. 남의 책상 의자에 앉았으면 일으켜 세워요 (변기는 괜찮아요)
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		local seatPart = humanoid and humanoid.SeatPart
		if humanoid and seatPart and seatPart.Name == "Seat" and seatPart ~= d.desk.seat then
			for _, child in seatPart:GetChildren() do
				if child:IsA("Weld") and child.Name == "SeatWeld" then
					child:Destroy()
				end
			end
			humanoid.Sit = false
			remotes.Notify:FireClient(player, "🙅 다른 사람 자리예요! ⭐ 내 자리로")
		end

		-- 1. 지금 상태
		local previous = d.state
		if isSeated(player, d) then
			d.toiletTime, d.coffeeTime = 0, 0
			if d.returnUntil and now >= d.returnUntil then
				d.returnUntil = nil
				d.deskAction = "work"
				d.lastReturnEnd = now
				d.nearMissUsed = false
			end
			d.state = if d.returnUntil then "returning" else d.deskAction
			if d.activity then
				endActivity(d) -- 자리에 앉으면 돌아다니던 농땡이는 끝
			end
		else
			d.deskAction = "work" -- 일어나면 다시 앉을 때는 일하는 상태
			d.returnUntil = nil
			local activity = d.activity
			local inPantry = inZone(office.pantryZone, root.Position)
			-- 끝난 활동 정리
			if activity then
				local expired = activity.untilTime ~= nil and now >= activity.untilTime
				local leftPantry = activity.kind == "ramen" and not inPantry
				local tooFar = activity.kind == "chat"
					and (activity.coworker.removed or (activity.coworker.root.Position - root.Position).Magnitude > SalaryConfig.CHAT_RANGE)
				if expired or leftPantry or tooFar then
					if activity.kind == "docs" and expired then
						remotes.Notify:FireClient(player, "📄 서류 들고 너무 오래 돌아다녔어요. 이제 수상해 보여요!")
					end
					endActivity(d)
					activity = nil
				end
			end

			local onMeetingSeat = seatPart ~= nil and seatPart.Name == "MeetingSeat" and humanoid ~= nil and humanoid.SeatPart == seatPart
			local onLounger = seatPart ~= nil and seatPart.Name == "Lounger" and humanoid ~= nil and humanoid.SeatPart == seatPart
			local inHideBox = seatPart ~= nil and seatPart.Name == "HideSeat" and humanoid ~= nil and humanoid.SeatPart == seatPart
			local onGymSeat = seatPart ~= nil and seatPart.Name == "GymSeat" and humanoid ~= nil and humanoid.SeatPart == seatPart
			if inHideBox then
				d.state = "hiding" -- 📦 옥상 상자 속 (밖에서 안 보여요)
				d.hideTime = (d.hideTime or 0) + dt
				local tooSoon = now < (d.hideCooldownUntil or 0)
				if tooSoon or d.hideTime >= SalaryConfig.HIDE_MAX + fitnessEffect(d, "hide") then -- 🤸 유연성: 더 오래 숨어요 (최대 +15초)
					-- 답답해서 못 참고 튀어나와요
					d.hideTime = 0
					if not tooSoon then
						d.hideCooldownUntil = now + SalaryConfig.HIDE_COOLDOWN
					end
					for _, child in (seatPart :: BasePart):GetChildren() do
						if child:IsA("Weld") and child.Name == "SeatWeld" then
							child:Destroy()
						end
					end
					(humanoid :: Humanoid).Sit = false
					(humanoid :: Humanoid).Jump = true
					remotes.Notify:FireClient(
						player,
						if tooSoon
							then `📦 아직 숨이 차요… {math.ceil((d.hideCooldownUntil :: number) - now)}초 뒤에 다시 숨을 수 있어요`
							else `📦 너무 답답해서 상자 밖으로 튀어나왔어요! ({SalaryConfig.HIDE_COOLDOWN}초 동안은 못 들어가요)`
					)
				end
			else
				d.hideTime = 0
			end
			if inHideBox then
				-- (위에서 정했어요)
			elseif onMeetingSeat then
				d.state = "meeting" -- 📊 유리 회의실에서 회의하는 척 졸기
			elseif onLounger then
				d.state = "lounger" -- 🏖️ 옥상 선베드 일광욕
			elseif onGymSeat then
				d.state = "gym" -- 🏋️ 체력 단련실 운동기구에서 땀 흘리기
				d.gymMachine = (seatPart :: BasePart):GetAttribute("Machine")
			elseif Employees.hooks.onRoof and Employees.hooks.onRoof(root.Position) then
				d.state = "rooftop" -- 🌬️ 옥상 바람 쐬기
			elseif inZone(office.toiletZone, root.Position) then
				d.state = "toilet"
				d.toiletTime += dt
			elseif office.candyZone and inZone(office.candyZone, root.Position) then
				d.state = "candy" -- 🍭 공원 흡연구역에서 사탕 물기 (화장실처럼 자리 비움 시간이 쌓여요)
				d.toiletTime += dt
			elseif activity and activity.kind == "ramen" then
				d.state = "ramen"
			elseif inPantry then
				d.state = "coffee"
				d.coffeeTime += dt
			elseif activity then
				d.state = activity.kind -- "docs" 또는 "chat"
			elseif office.inStreet and office.inStreet(root.Position) then
				d.state = "street" -- 🛍️ 눈치 스트리트 구경 (옥상처럼 돈이 쌓여요, 👮 경비원 주의)
			else
				d.state = "roam"
			end
		end
		local info = States[d.state]
		-- 🕵️‍ 농땡이로 돈 버는 중이면 시작 시각을 기억해요 (오래 할수록 부장님이 확인하러 올 확률 ↑)
		if d.state ~= "work" and d.state ~= "returning" and (info.income or 0) > 0 then
			d.slackSince = d.slackSince or now
		else
			d.slackSince = nil
		end
		if d.state ~= previous then
			updateBubble(player, d.state)
			if info.payLabel and d.state ~= "work" then
				unlock(player, d, `action_{d.state}`, info.emoji, info.name)
				local allMobile = true
				for _, mobileState in MOBILE_STATES do
					if not d.profile.collection[`action_{mobileState}`] then
						allMobile = false
					end
				end
				if allMobile then
					unlockAchievement(player, d, "mobile")
				end
				publishCollection(player, d)
			end
		end

		-- 처음 변기에 앉으면 주식 입문 지원금
		if d.state == "toilet" and not d.profile.stockGift and isOnToilet(player) then
			d.profile.stockGift = true
			d.profile.money += SalaryConfig.STOCK_STARTER_GIFT
			remotes.Bonus:FireClient(player, "🧻 화장실 증권 입문 지원금!", SalaryConfig.STOCK_STARTER_GIFT)
		end

		-- 업적 체크
		if d.state == "toilet" and d.toiletTime >= 50 then
			unlockAchievement(player, d, "toilet_long")
		end
		if dayCycle.phase == "lunch" and (d.state == "sleep" or d.state == "recline") then
			unlockAchievement(player, d, "lunch_nap")
		end

		-- 1.5 🎧 화상회의 하는 척: 가끔 질문이 와요
		if SalaryConfig.MEETING_OLD and d.state == "video" and dayCycle.phase == "work" and not daily(d).halfday then
			if not d.videoQ and now >= d.videoNext then
				if d.videoNext == 0 then
					d.videoNext = now + math.random(SalaryConfig.VIDEO_GAP[1], SalaryConfig.VIDEO_GAP[2]) -- 막 시작했으면 조금 있다가
				else
					local question = SalaryConfig.VideoQuestions[videoDeck()] -- 🃏 다 볼 때까지 안 겹쳐요
					local order = { 1, 2, 3 }
					for i = #order, 2, -1 do
						local j = math.random(1, i)
						order[i], order[j] = order[j], order[i]
					end
					local options = {}
					for _, index in order do
						table.insert(options, question[2][index])
					end
					local id = math.random(1, 1000000000)
					d.videoQ = { id = id, correct = table.find(order, 1) :: number, deadline = now + SalaryConfig.VIDEO_ANSWER }
					local text = string.gsub(question[1], "{name}", player.DisplayName)
					remotes.VideoQuestion:FireClient(player, id, text, options, SalaryConfig.VIDEO_ANSWER)
				end
			elseif d.videoQ and now > d.videoQ.deadline then
				videoFail(player, d, "🎧 대답을 못 했어요! 회의에서 멍때리다 걸렸어요…")
			end
		elseif d.videoQ or d.videoNext ~= 0 then
			-- 회의에서 나가면 질문도 끝
			if d.videoQ then
				remotes.VideoQuestion:FireClient(player, 0)
			end
			d.videoQ, d.videoNext = nil, 0
		end

		-- 😺 월급냥이 부장님 정신을 빼놓은 사이에 농땡이!
		if boss.distractedUntil and now < boss.distractedUntil and d.state ~= "work" and (States[d.state].income or 0) > 0 then
			unlockAchievement(player, d, "cat_distract")
		end

		-- 2. 돈 벌기 (농땡이는 직급 배율을 받아요)
		local onHalfDay = daily(d).halfday == true -- 🏖️ 반차: 쉬는 중 (수입 없음, 안 들킴)
		-- 💸 "+N원/초"가 왜 그만큼인지 내역 (화면의 수입 줄을 누르면 보여요): { 이름, 종류("+"/"×"/"0"), 값 }
		local parts: { { any } } = {}
		local multiplier = if onHalfDay then 0 elseif d.state == "work" then 1 else rankOf(d).bonus
		if d.state ~= "work" and not onHalfDay and rankOf(d).bonus ~= 1 then
			table.insert(parts, { `👔 {rankOf(d).name} 직급 배율`, "×", rankOf(d).bonus })
		end
		if d.state ~= "work" then
			local rebirth = SalaryConfig.rebirthBonus(d.profile.rebirths)
			multiplier *= rebirth -- 🔁 재입사 회차 보너스 (농땡이 수입)
			if rebirth ~= 1 then
				table.insert(parts, { `🔁 {d.profile.rebirths + 1}회차 재입사 보너스`, "×", rebirth })
			end
		end
		if events:is("audit") and d.state ~= "work" and office.insideOffice(root.Position) then -- (감사관이 있는 사무실 안에서만: 단지·옥상은 위험이 없으니 그대로)
			multiplier *= SalaryConfig.AUDIT_INCOME -- 🔍 감사 기간: 위험한 만큼 농땡이 수입 ×2
			table.insert(parts, { "🔍 감사 기간 (사무실 안)", "×", SalaryConfig.AUDIT_INCOME })
		end
		if d.buffs.taco and d.state ~= "work" then
			multiplier *= SalaryConfig.TACO_INCOME -- 🌮 든든 타코: 농땡이 수입 +25%
			table.insert(parts, { "🌮 든든 타코", "×", SalaryConfig.TACO_INCOME })
		end
		if onHalfDay then
			table.insert(parts, { "🏖️ 반차 중", "0", 0 })
		end
		if d.commute then
			multiplier = 0 -- 🚏 출근길엔 수입이 없어요 (대신 칼출근 보너스)
			table.insert(parts, { "🚏 출근길", "0", 0 })
		end
		local blackout = events:is("blackout")
		if blackout and (d.state == "work" or info.screen) then
			multiplier = 0 -- 💡 정전: 컴퓨터가 꺼져서 일도, 화면 농땡이도 돈이 안 나와요
			table.insert(parts, { "💡 정전 (컴퓨터 꺼짐)", "0", 0 })
		end
		local certBonus = if d.state == "work" and hasCert(d, "computer") then 1 else 0
		if certBonus > 0 then
			table.insert(parts, 1, { "💻 컴활 자격증", "+", certBonus })
		end
		local baseIncome = info.income + certBonus -- 💻 컴활: 일하기 +1
		if d.state == "street" and office.streetScale then
			-- 💰 단지 산책: 건물 안 < 그늘 < 탁 트인 곳 (위험할수록 많이 벌어요)
			local scale, zone = office.streetScale(root.Position)
			if zone == "open" and ReplicatedStorage:GetAttribute("CampusRain") == true then
				scale = 1 -- 🌧️ 비 오는 날엔 탁 트인 곳 수당이 없어요 (대신 창밖 시선도 쉬어요)
			end
			if zone ~= "indoor" and ReplicatedStorage:GetAttribute("CampusBlossom") == true then
				scale *= SalaryConfig.BLOSSOM_INCOME -- 🌸 벚꽃 구경
			end
			baseIncome *= scale
			if scale ~= 1 then
				local zoneName = if zone == "open" then "☀️ 탁 트인 곳" elseif zone == "indoor" then "🏢 건물 안" else "🌳 그늘"
				table.insert(parts, 1, { `{zoneName} 산책 수당`, "×", math.floor(scale * 100 + 0.5) / 100 })
			end
			if zone == "open" and not d.openTipped then
				d.openTipped = true
				remotes.Notify:FireClient(player, "☀️ 탁 트인 곳! 단지 산책 수당 1.4배. 대신 👀 부장님이 창가에 서면 그대로 보여요. (그늘·창에서 안 보이는 곳 1배 · 건물 안 0.8배)")
			end
		end
		d.incomeRate = baseIncome * multiplier -- 화면에 "+N원/초"로 보여 줘요
		-- 내역이 바뀔 때만 보내요 (기본 수입 + 붙은 것들)
		local key = `{d.state}|{info.income}`
		for _, part in parts do
			key ..= `|{part[1]}{part[2]}{part[3]}`
		end
		if key ~= d.incomeKey then
			d.incomeKey = key
			player:SetAttribute("IncomeParts", HttpService:JSONEncode({ name = `{info.emoji} {info.name}`, base = info.income, parts = parts, work = d.state == "work" }))
		end
		local income = baseIncome * multiplier * dt
		d.today.earned[d.state] = (d.today.earned[d.state] or 0) + income
		d.today.seconds[d.state] = (d.today.seconds[d.state] or 0) + dt
		local catOnKeyboard = Employees.hooks.catOn ~= nil and Employees.hooks.catOn(d.desk) -- 🐾 월급냥이 키보드 위에!
		-- 📄 오늘 업무: 내 자리에 앉아만 있으면 쌓여요 (일하기든, 앉아서 하는 농땡이든) → 자연스럽게 자리로 돌아오게
		if isSeated(player, d) and not catOnKeyboard then
			d.workSeconds += dt * (if d.buffs.americano then SalaryConfig.AMERICANO_WORK elseif d.buffs.mixcoffee then SalaryConfig.MIXCOFFEE_WORK else 1) * (if d.buffs.cupbap then SalaryConfig.CUPBAP_WORK else 1) -- ☕ 아메리카노 / 믹스커피 · 🍚 컵밥
		end
		if d.state == "snack" then
			local held = d.heldSnack
			local snack = held and SalaryConfig.getSnack(held.id)
			if held and snack then
				held.progress += dt
				if held.progress >= snack.seconds then
					finishSnack(player, d)
				end
			else
				d.deskAction = "work"
			end
		end

		-- 2.6 🏋️ 체력 단련: 운동 게이지가 GYM_STAT_SECONDS초 동안 꽉 차면 그 기구의 스탯 +1 (서버에서만 계산)
		--   중간에 기구에서 내리거나 다른 기구로 바꾸면 게이지는 처음부터예요
		--   📅 스탯은 하루 GYM_DAILY_SETS번까지만 올라요 (그다음은 운동해도 게이지가 안 차요 · 농땡이 수입은 그대로)
		if d.state ~= "gym" or d.gymLastMachine ~= d.gymMachine then
			if (d.gymSeconds or 0) > 0 then
				d.gymSeconds = 0
				player:SetAttribute("GymProgress", 0)
			end
			d.gymLastMachine = if d.state == "gym" then d.gymMachine else nil
		end
		if d.state == "gym" then
			local machine = SalaryConfig.GymMachines[d.gymMachine or ""]
			local today = daily(d)
			local sets = tonumber(today.gymSets) or 0
			player:SetAttribute("GymSets", sets) -- (같은 값이면 화면에 다시 안 보내요)
			if machine and sets >= SalaryConfig.GYM_DAILY_SETS then
				-- 💦 오늘 운동 끝: 게이지는 멈춰 있어요
				if (d.gymSeconds or 0) > 0 then
					d.gymSeconds = 0
					player:SetAttribute("GymProgress", 0)
				end
			elseif machine then
				d.gymSeconds = (d.gymSeconds or 0) + dt
				player:SetAttribute("GymProgress", math.min(1, math.floor((d.gymSeconds :: number) / SalaryConfig.GYM_STAT_SECONDS * 100) / 100))
				if (d.gymSeconds :: number) >= SalaryConfig.GYM_STAT_SECONDS then
					d.gymSeconds = 0
					-- 꽉 찬 게이지를 잠깐 보여 준 뒤 0으로 (안 그러면 다음에 앉을 때 100%가 번쩍해요)
					task.delay(0.5, function()
						if player.Parent and (d.gymSeconds or 0) < 0.5 then
							player:SetAttribute("GymProgress", 0)
						end
					end)
					today.gymSets = sets + 1
					player:SetAttribute("GymSets", today.gymSets)
					local fitness = d.profile.fitness
					local gains = {}
					local levelUps = {}
					for _, statId in machine.stats do
						local before = SalaryConfig.fitnessLevel(fitness[statId])
						fitness[statId] = (tonumber(fitness[statId]) or 0) + 1
						local after = SalaryConfig.fitnessLevel(fitness[statId])
						local stat = SalaryConfig.getFitnessStat(statId)
						if stat then
							table.insert(gains, `{stat.emoji} {stat.name} +1`)
							if after > before then
								-- 🎉 레벨 업! ("💪 근력 Lv.3! 택배가 가벼워지고 슛이 정확해졌어요")
								table.insert(levelUps, `🎉 {stat.emoji} {stat.name} Lv.{after}! {SalaryConfig.FitnessLevelUpText[statId] or ""}`)
							end
						end
					end
					-- ⚡ 민첩성이 오르면 지금 걷는 속도도 바로 반영 (평소 속도로 걷고 있을 때만: 택배·숨기·망원경 중엔 그대로)
					player:SetAttribute("Fitness", HttpService:JSONEncode(fitness))
					local humanoid = getHumanoid(player)
					if humanoid then
						local agilityLevel = SalaryConfig.fitnessLevel(fitness.agility)
						local prevWalk = 16 * (1 + SalaryConfig.fitnessEffect("walk", agilityLevel - 1)) -- 지난 레벨의 평소 속도
						if math.abs(humanoid.WalkSpeed - prevWalk) < 0.05 or math.abs(humanoid.WalkSpeed - 16) < 0.05 then
							humanoid.WalkSpeed = SalaryConfig.walkSpeed(player, 16)
						end
					end
					remotes.Notify:FireClient(player, `{machine.emoji} {table.concat(gains, " · ")} ({today.gymSets}/{SalaryConfig.GYM_DAILY_SETS})`)
					for i, text in levelUps do
						task.delay(1.2 * i, function()
							if player.Parent then
								remotes.Notify:FireClient(player, text)
							end
						end)
					end
					if today.gymSets >= SalaryConfig.GYM_DAILY_SETS then
						task.delay(1.2 * (#levelUps + 1), function()
							if player.Parent then
								remotes.Notify:FireClient(player, `💦 오늘 운동 끝! ({SalaryConfig.GYM_DAILY_SETS}/{SalaryConfig.GYM_DAILY_SETS})`)
							end
						end)
					end
					-- 🏋️ 스탯 효과는 각 판정 자리에서 SalaryConfig.fitnessEffectFor / playerFitnessEffect로 읽어요
					--   (💪 Missions 택배·RoofHoop · 🔋 awayLimit·눈치 · ⚡ 복귀·걷는 속도 · 🤸 상자·졸기 · ⚖️ Claw·다트/비행기 화면)
				end
			end
		end

		-- 2.5 🖥️ 자리 부재 게이지 (컴퓨터 자동 감지 시스템)
		--   근무 중 자리를 비우면 차오르고, 앉아 있으면 줄어요.
		--   소방 훈련·워크숍(나가야 하니까)·점심시간엔 멈춰요.
		--   💡 정전 때는 내 컴퓨터가 꺼져서 기록이 날아가요 → 0%로 초기화
		-- 🚏 출근길: 자리에 앉으면 끝. 일찍 앉으면 보너스, 너무 늦으면 지각 (그동안은 게이지·경비원 모두 봐줘요)
		-- 🧭 출근길 안내 (내 화면에만 선과 목적지가 떠요): 단지에서는 로비 엘리베이터, 사무실 층에서는 내 자리
		if d.commute and not isSeated(player, d) and dayCycle.phase ~= "offwork" and not onHalfDay then
			local inOffice = office.insideOffice(root.Position) or root.Position.Y > 150 -- (엘리베이터 칸 안도 "올라온 뒤"로 쳐요)
			local target = if inOffice or not office.commuteLobby then d.desk.seat.Position else office.commuteLobby
			if player:GetAttribute("CommuteTarget") ~= target then
				player:SetAttribute("CommuteTarget", target)
				player:SetAttribute("CommuteLabel", if inOffice then "🪑 내 자리" else "🏢 우리 회사 엘리베이터")
			end
		elseif player:GetAttribute("CommuteTarget") ~= nil then
			player:SetAttribute("CommuteTarget", nil)
		end
		if d.commute then
			if dayCycle.phase == "offwork" or onHalfDay then
				d.commute = nil
			elseif isSeated(player, d) then
				d.commute = nil
				if dayCycle.minute <= SalaryConfig.COMMUTE_EARLY then
					local bonus = math.floor(rankOf(d).basePay * SalaryConfig.COMMUTE_BONUS)
					d.profile.money += bonus
					adjustSpeed(player, d, "punctual", true, SalaryConfig.COMMUTE_EARLY_DELTA, "🌅 칼출근")
					publish(player, d)
					remotes.Notify:FireClient(player, `🌅 칼출근! 부장님이 흐뭇해해요. 보너스 +{bonus}원 · 오늘의 의심도 속도 {SalaryConfig.COMMUTE_EARLY_DELTA}`)
				else
					remotes.Notify:FireClient(player, "🏢 출근 완료! 오늘도 눈치껏 버텨 봐요.")
				end
			elseif dayCycle.minute > SalaryConfig.COMMUTE_LATE then
				d.commute = nil
				adjustSpeed(player, d, "late", true, SalaryConfig.COMMUTE_LATE_DELTA, "⏰ 지각")
				local todayRecord = d.today :: any
				todayRecord.reviewLate = true -- 📊 인사평가 근태
				remotes.Notify:FireClient(player, `⏰ 지각! 부장님이 벼르고 있어요. 오늘의 의심도 속도 +{SalaryConfig.COMMUTE_LATE_DELTA} (이제 자리 부재 게이지도 차요)`)
			end
		end
		local commuting = d.commute == true
		-- 🍚 점심시간: 곧 1시 알림 → 1시 20분까지 단지에 남아 있으면 지각
		local onCampus = office.inStreet ~= nil and office.inStreet(root.Position)
		if dayCycle.phase == "lunch" and not d.lunchWarned and dayCycle.minute >= SalaryConfig.LUNCH_WARN then
			d.lunchWarned = true
			if onCampus or (Employees.hooks.onRoof ~= nil and Employees.hooks.onRoof(root.Position)) then
				remotes.Notify:FireClient(player, `🍚 곧 {SalaryConfig.clockText(SalaryConfig.LUNCH_END)}예요! 슬슬 사무실로 돌아가요. ({SalaryConfig.clockText(SalaryConfig.LUNCH_LATE)}까지 단지나 옥상에 있으면 지각)`)
			end
		end
		if d.lunchDue and dayCycle.phase == "work" and dayCycle.minute >= d.lunchDue then
			d.lunchDue = nil
			local onRoof = Employees.hooks.onRoof ~= nil and Employees.hooks.onRoof(root.Position)
			if (onCampus or onRoof) and not onHalfDay and boss.active then
				d.suspicion = math.min(99, d.suspicion + SalaryConfig.LUNCH_LATE_SUSPICION)
				local todayRecord = d.today :: any
				todayRecord.reviewLunchLate = true -- 📊 인사평가 근태
				remotes.Notify:FireClient(player, `⏰ 점심 지각! 부장님이 빈자리를 봤어요. 의심도 +{SalaryConfig.LUNCH_LATE_SUSPICION}`)
			end
		end
		local gaugeOn = dayCycle.phase == "work" and not events:is("drill") and not events:is("workshop") and not blackout and not onHalfDay and not commuting
		if blackout then
			d.away, d.awayWarned = 0, false -- 컴퓨터 꺼짐: 기록 초기화
		elseif gaugeOn and not isSeated(player, d) and not ((d :: any).patrolUntil and now < (d :: any).patrolUntil) then -- (🔦 순찰 중에는 자리 부재가 안 쌓여요)
			local smoothie = if d.buffs.smoothie then SalaryConfig.SMOOTHIE_AWAY elseif d.buffs.vitamin then SalaryConfig.VITAMIN_AWAY else 1 -- 🍹 에너지 스무디 / 🧃 비타민 음료
			smoothie *= if d.buffs.hotdog then SalaryConfig.HOTDOG_AWAY else 1 -- 🌭 핫도그
			local late = if dayCycle.minute >= SalaryConfig.AWAY_LATE_FROM then SalaryConfig.AWAY_LATE_SCALE else 1 -- 🕟 4시 반 이후엔 절반 속도
			-- 👔 이사: 임원실·옥상에서는 자리 부재가 절반 속도 (임원은 "바람 쐬러 갔다"로 통해요)
			local execPlace = Employees.inExecRoom(root.Position) or (Employees.hooks.onRoof ~= nil and Employees.hooks.onRoof(root.Position))
			local exec = if d.profile.rank >= SalaryConfig.EXEC_RANK and execPlace then SalaryConfig.EXEC_AWAY else 1
			d.away = math.min(100, d.away + 100 / awayLimit(d) * smoothie * late * exec * dt)
			if late < 1 and not d.lateTipped then
				d.lateTipped = true
				remotes.Notify:FireClient(player, "🕟 4시 반! 다들 슬슬 풀어지는 시간이에요. 자리 부재 게이지가 절반 속도로 차요.")
			end
			if d.away >= SalaryConfig.AWAY_WARN and not d.awayWarned then
				d.awayWarned = true
				remotes.AwayAlert:FireClient(player)
			end
			if d.away >= 100 then
				caught(player, d, "자동 감지 시스템에 걸렸어! 자리 비우고 어디 갔었어?!")
			end
		elseif not isSeated(player, d) then
			-- 게이지가 멈춘 시간 (점심 등): 그대로 둬요
		else
			d.away = math.max(0, d.away - SalaryConfig.AWAY_RECOVER * dt)
			if d.away < SalaryConfig.AWAY_WARN - 20 then
				d.awayWarned = false
			end
		end
		if d.fired then
			return
		end

		-- 3. 의심도 (점심시간에는 부장이 없어서 안전)
		local decay = SalaryConfig.SUSPICION_DECAY * (if hasItem(d, "plant") then 1.25 else 1)
			* (if ReplicatedStorage:GetAttribute("Sunset") == true and Employees.hooks.onRoof and Employees.hooks.onRoof(root.Position) then SalaryConfig.SUNSET_DECAY else 1) -- 🌅 노을 보며 힐링
			* (if d.buffs.latte then SalaryConfig.LATTE_DECAY elseif d.buffs.yuja then SalaryConfig.YUJA_DECAY else 1) -- 🥛 바닐라 라떼 / 🍵 유자차
			* (if d.buffs.gangjeong then SalaryConfig.GANGJEONG_DECAY else 1) -- 🍗 닭강정
		if dayCycle.phase == "work" and boss.active then
			local rate = info.detect
			local coffeeGrace = if hasItem(d, "tumbler") then 90 else SalaryConfig.COFFEE_GRACE
			if d.state == "coffee" and d.coffeeTime <= coffeeGrace then
				rate = 0 -- 아직은 커피 타는 중으로 보여요
			end
			if info.screen then
				rate *= 1 - upgradeValue(d, "monitor") -- 🖥️ 좋은 모니터
			end
			if info.screen and hasItem(d, "cover") then
				rate *= 0.7
			end
			if d.state == "sleep" or d.state == "recline" then
				rate *= 1 - fitnessEffect(d, "sleep") -- 🤸 유연성: 졸기·의자 젖히기가 덜 들켜요 (최대 -20%)
			end
			if blackout then
				rate = 0 -- 💡 정전: 깜깜해서 무슨 농땡이를 해도 안 보여요 (케이크·간식·폰·수다 전부)
			end
			if d.state == "phone" then
				rate *= SalaryConfig.PHONE_GAME_SUSPICION -- 📱 폰 게임은 느긋하게 (10배 느리게)
			end
			if d.state == "video" and not SalaryConfig.MEETING_OLD then
				rate *= SalaryConfig.MEETING_SUSPICION -- 🎧 회의 중: 회의하는 모습이라 의심도가 느리게 차요
			end
			if onHalfDay or commuting then
				rate = 0 -- 🏖️ 반차 중엔 아무도 뭐라 안 해요 (🚏 출근길도요)
			end
			rate *= d.speed -- ⚡ 오늘의 의심도 속도 (회식·꽃다발·적발·감사관 의심… 다 여기에 들어 있어요)
			local raised = false
			if rate > 0 then
				local seen, distance = boss:canSee(character)
				if seen and Employees.hooks.windowBusy and Employees.hooks.windowBusy() and office.insideOffice(root.Position) then
					seen = false -- 🪟 부장님이 창밖(단지)을 내려다보는 중이라 사무실 안은 못 봐요
				end
				if seen and blackout and distance > boss.range * 0.5 then
					seen = false -- 어두워서 멀리는 안 보여요
				end
				if seen and isSeated(player, d) and distance > boss.range - upgradeValue(d, "partition") then
					seen = false -- 🧱 높은 파티션 덕분에 멀리서는 안 보여요
				end
				local roofMultiplier = 1
				if seen and not office.insideOffice(root.Position) then
					-- 👀 사무실 밖(공원·거리 등)에서 들켰어요: 부장님이 멈춰 서서 나만 노려봐요 + 의심도 더 빨리
					boss:stare(character)
					if boss.stareAt == character then
						roofMultiplier = SalaryConfig.OUTSIDE_STARE_MULTIPLIER
					end
				end
				local sightRange = boss.range
				if not seen and Employees.hooks.guardSees then
					-- 👮 사무실 밖(옥상·공원·거리) 경비원: 보이면 멈춰 서서 나를 계속 노려봐요
					local guardStaring
					seen, distance, guardStaring, sightRange = Employees.hooks.guardSees(character)
					if seen then
						roofMultiplier = (if guardStaring then SalaryConfig.GUARD_STARE_MULTIPLIER else SalaryConfig.GUARD_DETECT_MULTIPLIER) * guardCalm(d, now)
					end
				end
				if seen then
					local closeness = math.clamp(1.5 - distance / (sightRange or boss.range), 0.5, 1.5)
					d.suspicion += rate * closeness * roofMultiplier * SalaryConfig.SUSPICION_SPEED * dt
					raised = true
				elseif Employees.hooks.windowSees and Employees.hooks.windowSees(root.Position) then
					-- 👀 부장님이 창가에서 단지를 내려다보는 중: 지붕·나무 밑이 아니면 보여요
					d.suspicion += rate * SalaryConfig.WINDOW_MULTIPLIER * SalaryConfig.SUSPICION_SPEED * dt
					raised = true
				end
			end

			-- 🔔 인기척 센서: 자리에서 농땡이 중에 부장님이 가까이 오면 📳
			local sensorRange = upgradeValue(d, "sensor")
			if sensorRange > 0 and d.state ~= "work" and d.state ~= "returning" and isSeated(player, d) and now >= (d.sensorCooldownUntil or 0) then
				local bossRoot = boss.root
				if bossRoot and boss.model.Parent then
					local gap = (bossRoot.Position - root.Position).Magnitude
					if gap <= sensorRange then
						d.sensorCooldownUntil = now + SalaryConfig.SENSOR_COOLDOWN
						remotes.SensorAlert:FireClient(player, math.floor(gap))
					end
				end
			end

			-- 🤫 친한 동료(❤️❤️❤️ 이상)가 근처에 있으면 부장님이 다가올 때 "쉿! 부장님 와요"
			--   (위장 감사관은 안 알려 줘요 😏 · 쿨타임 있음)
			do
				local bossRoot = boss.root
				local gap = if bossRoot and boss.model.Parent then (bossRoot.Position - root.Position).Magnitude else nil
				local approaching = gap ~= nil and d.whisperGap ~= nil and gap < d.whisperGap - 0.05
				d.whisperGap = gap
				if approaching and rate > 0 and d.state ~= "work" and d.state ~= "returning"
					and (gap :: number) <= SalaryConfig.FRIEND_WHISPER_BOSS and now >= (d.whisperCooldownUntil or 0)
				then
					local friendship = d.profile.friendship or {}
					for _, c in coworkers.list() do
						if not c.auditor and not c.borrowed
							and SalaryConfig.friendLevel(friendship[c.name]) >= SalaryConfig.FRIEND_WHISPER_LEVEL
							and (c.root.Position - root.Position).Magnitude <= SalaryConfig.FRIEND_WHISPER_NEAR
						then
							d.whisperCooldownUntil = now + SalaryConfig.FRIEND_WHISPER_COOLDOWN
							Npc.say(c.model, "쉿! 부장님 와요!", 2)
							remotes.Notify:FireClient(player, `🤫 {c.name}: "쉿! 부장님 와요!" (친한 동료의 귓속말)`, 3)
							break
						end
					end
				end
			end

			-- 📸 감사관: 농땡이를 보면 📷 카메라를 들고 → 그때도 농땡이 중이면 찰칵!
			--   (내 자리 농땡이 + 화장실·회의실·수다만! 어슬렁·탕비실 등은 봐줘요. 일하기를 누르면 허둥지둥 복귀 중도 안전)
			if events:is("audit") and not onHalfDay then
				local deskSlacking = rate > 0
					and d.state ~= "work"
					and d.state ~= "returning"
					and (isSeated(player, d) or SalaryConfig.AUDIT_PHOTO_STATES[d.state] == true) -- 🚽📊💬도 찍혀요
				local watcher = if deskSlacking then events:auditWatcher(character) else nil
				if d.photoAimUntil then
					if now >= d.photoAimUntil then
						d.photoAimUntil = nil
						d.photoCooldownUntil = now + SalaryConfig.AUDIT_PHOTO_COOLDOWN
						-- 카메라를 이미 겨눴으니, 그때까지 농땡이 중이면 찰칵!
						--   일하기(허둥지둥 복귀 포함)만 안전. 자리를 떠서 도망가면 🪑 빈자리가 찍혀요
						local working = d.state == "work" or d.state == "returning"
						-- (어디 있는지로 판단해요: 정전·반차로 들킬 걱정이 없어진 것과 자리를 뜬 건 달라요)
						local fled = not working and not isSeated(player, d) and SalaryConfig.AUDIT_PHOTO_STATES[d.state] ~= true
						-- 👔 최고급 마네킹이 앉아 있으면 감사관이 빈자리를 나로 착각해요
						local fooled = fled and not events.auditRevealed and seatedDoll(d) == "dummy_pro"
						if fooled and d.photoWatcher then
							Npc.say(d.photoWatcher.model, "음, 열심히 일하는군… 찰칵.", 1.5)
							remotes.AuditPhoto:FireClient(player, "miss", d.today.photos or 0)
							remotes.Notify:FireClient(player, "👔 감사관이 마네킹을 나로 착각했어요! 빈자리 사진 무효")
						elseif (deskSlacking or fled) and not events.auditRevealed and d.photoWatcher then
							watcher = d.photoWatcher
							local wasReported = auditReported(d)
							local count
							if fled then
								d.today.emptyPhotos = (d.today.emptyPhotos or 0) + 1
								count = d.today.emptyPhotos
								Npc.say(watcher.model, "빈자리라… 찰칵.", 1.5)
							else
								d.today.photos = (d.today.photos or 0) + 1
								count = d.today.photos
								Npc.say(watcher.model, "찰칵.", 1.5)
							end
							remotes.AuditPhoto:FireClient(player, if fled then "empty" else "shot", count)
							adjustSpeed(player, d, "auditPhoto")
							if not wasReported and auditReported(d) then
								remotes.Notify:FireClient(
									player,
									(if fled then `🪑 빈자리 사진 {count}장!` else `📸 농땡이 사진 {count}장!`)
										.. ` 감사 보고서가 올라가요 → 퇴근 때 감봉 -{SalaryConfig.caughtPenalty(d.profile.rank)}원 + 경고 1개 (감사관 정체를 밝히면 폐기!)`
								)
							end
						else
							remotes.AuditPhoto:FireClient(player, "miss", d.today.photos or 0)
						end
					end
				elseif watcher and now >= (d.photoCooldownUntil or 0) and not auditReported(d) then -- (처벌이 정해지면 그날은 그만 찍어요)
					d.photoAimUntil = now + SalaryConfig.AUDIT_PHOTO_WINDUP
					d.photoWatcher = watcher
					events:auditAim(watcher, SalaryConfig.AUDIT_CAMERA_SHOW) -- 📷는 잠깐만 (눈치껏 봐야 해요)
					remotes.AuditPhoto:FireClient(player, "aim", d.today.photos or 0)
				end
			end

			-- 👀 이과장: 농땡이를 LEE_NOTICE초 보면 고자질
			-- (과장부터는 동급이라 이과장이 고자질하지 않아요)
			local leeSees = d.profile.rank < SalaryConfig.LEE_IGNORE_RANK and lee:sees(character)
			if leeSees and now < d.leeCooldownUntil then
				d.leeWatch = 0 -- (막 고자질했거나 커피로 눈감아 준 직후: 한동안은 안 지켜봐요)
			elseif leeSees and rate > 0 then
				d.leeWatch += dt
				if d.leeWatch >= SalaryConfig.LEE_NOTICE and now >= d.leeCooldownUntil then
					d.leeWatch = 0
					d.leeCooldownUntil = now + SalaryConfig.LEE_COOLDOWN
					if onHalfDay then
						-- 🏖️ 반차 중이에요
					elseif daily(d).coffee then
						lee:say("…☕ 정기권 고객님이시네~ 못 본 걸로!", 3) -- 🎟️ 커피 정기권: 오늘은 몇 번이든
						unlockAchievement(player, d, "lee_bribe")
						publishCollection(player, d)
					elseif d.leeBribed then
						d.leeBribed = false
						d.leeCooldownUntil = now + SalaryConfig.LEE_BRIBE_GRACE -- (한동안은 나를 안 지켜봐요)
						lee:say("…☕ 커피 값으로 못 본 걸로 할게요~", 3)
						remotes.Notify:FireClient(player, `☕ 이과장이 커피 덕분에 눈감아 줬어요! 잠깐은 안 쳐다봐요. (커피 효과는 이걸로 끝 · 하루 종일은 🎟️ 커피 정기권)`)
						unlockAchievement(player, d, "lee_bribe")
						publishCollection(player, d)
					else
						d.suspicion += SalaryConfig.LEE_TATTLE
						adjustSpeed(player, d, "leeTattle")
						raised = true
						lee:say(`부장님~ {player.DisplayName} 씨 또 놀아요~`, 3)
						boss:callTo(root.Position)
						remotes.Notify:FireClient(player, "😱 이과장이 고자질했어요! 부장님이 이쪽으로 와요!")
					end
				end
			elseif leeSees and d.leeWatch > 0 then
				-- 들키기 직전에 일하는 척 성공!
				d.leeWatch = 0
				unlockAchievement(player, d, "lee_dodge")
				publishCollection(player, d)
			elseif not leeSees then
				d.leeWatch = 0
			end
			-- 🤨 쉬지 않고 오래 농땡이: 안 보여도 "요즘 저 친구 뭐 하지?" 의심도가 슬금슬금
			if d.slackSince and (d.state ~= "video" or SalaryConfig.MEETING_OLD) and not onHalfDay and not blackout and now - d.slackSince >= SalaryConfig.SLACK_HUNCH_AFTER + fitnessEffect(d, "hunch") + (if d.state == "street" then SalaryConfig.STREET_HUNCH_EXTRA else 0) then -- 🔋 지구력: 눈치가 늦게 (최대 +30초)
				local hunch = SalaryConfig.SLACK_HUNCH_RATE * d.speed * SalaryConfig.SUSPICION_SPEED * 3
					* (if d.state == "phone" then SalaryConfig.PHONE_GAME_SUSPICION else 1)
				d.suspicion += hunch * dt
				raised = true
				if not d.hunchWarned then
					d.hunchWarned = true
					remotes.Notify:FireClient(player, "🤨 너무 오래 놀았어요… 잠깐 일하기로!")
				end
			elseif not d.slackSince then
				d.hunchWarned = false
			end
			if not raised then
				d.suspicion = math.max(0, d.suspicion - decay * dt)
			end

			-- 4. 아슬아슬 보너스
			--   (하루 NEAR_MISS_DAILY_MAX번까지, 한 번 받으면 NEAR_MISS_COOLDOWN초 쉬어요)
			--   ① 복귀하자마자 부장님이 봤을 때  ② 의심도가 NEAR_MISS_DANGER 넘게 찼다가 안 걸리고 NEAR_MISS_SAFE 밑으로 내려왔을 때
			local function nearMissReady(): boolean
				return (d.today.nearMissCount or 0) < SalaryConfig.NEAR_MISS_DAILY_MAX
					and now - (d.lastNearMiss or -999) >= SalaryConfig.NEAR_MISS_COOLDOWN
			end
			local function awardNearMiss(label: string)
				d.lastNearMiss = now
				d.today.nearMissCount = (d.today.nearMissCount or 0) + 1
				local bonus = SalaryConfig.NEAR_MISS_BONUS * d.combo
				d.today.nearMiss += bonus
				if Employees.simulationObserve then
					pcall(function()
						local visible = boss:canSee(character)
						Employees.simulationObserve("near_miss_award", {playerId = player.UserId,
							reason = label, suspicion = d.suspicion, distance = (root.Position - boss.root.Position).Magnitude,
							bossVisible = visible, state = d.state, action = d.deskAction, amount = bonus, combo = d.combo,
							count = d.today.nearMissCount, total = d.today.nearMiss,
							secondsSinceReturn = if d.lastReturnEnd then now - d.lastReturnEnd else nil})
					end)
				end
				d.profile.stats.nearMiss += 1
				remotes.NearMiss:FireClient(player, bonus, d.combo, SalaryConfig.NEAR_MISS_DAILY_MAX - d.today.nearMissCount, label)
				unlockAchievement(player, d, "near_miss")
				if d.combo >= SalaryConfig.MAX_COMBO then
					unlockAchievement(player, d, "combo_max")
				end
				publishCollection(player, d)
				d.combo = math.min(d.combo + 1, SalaryConfig.MAX_COMBO)
			end
			if
				d.state == "work"
				and not d.nearMissUsed
				and d.lastReturnEnd
				and now - d.lastReturnEnd <= SalaryConfig.NEAR_MISS_WINDOW
				and nearMissReady()
			then
				local seen, distance = boss:canSee(character)
				if seen and distance < 35 then -- (사무실이 넓어져서 25 → 35)
					d.nearMissUsed = true
					awardNearMiss("아슬아슬!")
				end
			end
			-- ② 의심도 탈출
			if d.suspicion >= SalaryConfig.NEAR_MISS_DANGER and d.suspicion < 100 then
				d.suspicionDanger = true
			elseif d.suspicionDanger and d.suspicion <= SalaryConfig.NEAR_MISS_SAFE then
				d.suspicionDanger = false
				if nearMissReady() then
					awardNearMiss("아슬아슬 탈출!")
				end
			end

			if d.suspicion >= 100 then
				guardOrBossCatch(player, d, root)
			end
		elseif dayCycle.phase == "work" and not onHalfDay and not commuting and not blackout and Employees.hooks.guardSees and not office.insideOffice(root.Position) then
			-- 🎟️ 부장님이 출장 중이어도 경비원은 그대로 근무해요 (사무실 밖만)
			local rate = (info.detect or 0) * d.speed * (if d.state == "phone" then SalaryConfig.PHONE_GAME_SUSPICION else 1)
			local seen, distance, guardStaring, sightRange = false, math.huge, false, SalaryConfig.GUARD_RANGE
			if rate > 0 then
				seen, distance, guardStaring, sightRange = Employees.hooks.guardSees(character)
			end
			if seen then
				local closeness = math.clamp(1.5 - distance / (sightRange or SalaryConfig.GUARD_RANGE), 0.5, 1.5)
				local multiplier = (if guardStaring then SalaryConfig.GUARD_STARE_MULTIPLIER else SalaryConfig.GUARD_DETECT_MULTIPLIER) * guardCalm(d, now)
				d.suspicion += rate * closeness * multiplier * SalaryConfig.SUSPICION_SPEED * dt
				if d.suspicion >= 100 then
					guardOrBossCatch(player, d, root)
				end
			else
				d.suspicion = math.max(0, d.suspicion - decay * dt)
			end
		else
			d.suspicion = math.max(0, d.suspicion - decay * dt)
		end
	end

	local accumulator = 0
	RunService.Heartbeat:Connect(function(dt)
		accumulator += dt
		if accumulator < TICK then
			return
		end
		local step = accumulator
		accumulator = 0
		for player, d in data do
			if dayCycle.phase ~= "offwork" then
				tick(player, d, step)
			end
			publish(player, d)
		end
	end)

	---------------------------------------------------------------- ☕ 이과장 커피 상납
	lee.onBribe = function(player: Player): boolean
		local d = data[player]
		if not d or d.fired then
			return false
		end
		if d.leeBribed then
			remotes.Notify:FireClient(player, "☕ 오늘은 이미 커피를 드렸어요.")
			return false
		end
		if d.profile.money < SalaryConfig.LEE_BRIBE_COST then
			remotes.Notify:FireClient(player, `☕ 커피 살 돈이 없어요… ({SalaryConfig.LEE_BRIBE_COST}원 필요)`)
			return false
		end
		d.profile.money -= SalaryConfig.LEE_BRIBE_COST
		d.leeBribed = true
		remotes.Notify:FireClient(player, "☕ 커피 상납 완료! 이과장 고자질을 한 번 막아 줘요. (막아 준 뒤 잠깐은 안 쳐다봐요 · 하루 종일은 🎟️ 커피 정기권)")
		publish(player, d)
		return true
	end

	---------------------------------------------------------------- 🏢 스카우트 제의 수락 → 새 회사 사무실로
	---------------------------------------------------------------- 🪑 책상 배치: 산 사무용품을 놓기/치우기
	local allowDesk = RateLimit.new(0.3)
	remotes.ToggleDeskItem.OnServerEvent:Connect(function(player, itemId)
		if not allowDesk(player) then
			return
		end
		local d = data[player]
		local item = typeof(itemId) == "string" and SalaryConfig.getItem(itemId)
		if not d or not item or item.consumable or not hasItem(d, item.id) then
			return
		end
		local hidden = d.profile.deskHidden
		if hidden[item.id] then
			hidden[item.id] = nil
			-- 의자에는 인형 하나만: 다른 인형은 치워요
			if item.id == "dummy" then
				hidden.dummy_pro = if hasItem(d, "dummy_pro") then true else nil
			elseif item.id == "dummy_pro" then
				hidden.dummy = if hasItem(d, "dummy") then true else nil
			end
		else
			hidden[item.id] = true
		end
		publish(player, d)
		buildDeskItems(d)
		local isDoll = item.id == "dummy" or item.id == "dummy_pro"
		remotes.Notify:FireClient(
			player,
			if hidden[item.id]
				then `{item.emoji} {item.name}을(를) 서랍에 넣었어요.` .. (if isDoll then " (자리 비움 효과 꺼짐)" else " (효과는 그대로!)")
				else `{item.emoji} {item.name}을(를) 책상에 놓았어요.`
		)
	end)

	function moveCompany(player: Player, d: EmployeeData): boolean
		local target = SalaryConfig.companyForRank(d.profile.rank)
		if target.id == office.companyId or d.moving then
			return false
		end
		d.moving = true
		remotes.Notify:FireClient(player, `📦 {target.name}(으)로 짐 싸서 이동 중…`)
		save(player, d) -- 이동하기 전에 꼭 저장 (새 서버가 이 저장을 읽어서 사무실을 정해요)
		-- 그 회사 사무실 서버로 (자리가 있는 서버가 있으면 거기로, 없으면 새 서버를 열어요)
		local ok, message = Matchmaking.send(player, target.id)
		if ok then
			-- 텔레포트가 나중에 실패하면 (서버 혼잡 등) 다시 출근할 수 있게 풀어 줘요
			task.delay(20, function()
				if player.Parent and data[player] == d and d.moving then
					d.moving = false
					remotes.Notify:FireClient(player, "📦 이동이 늦어지고 있어요. [출근하기]를 다시 눌러 주세요.")
				end
			end)
		else
			d.moving = false
			if message then
				remotes.Notify:FireClient(player, message)
			end
		end
		return ok
	end
	---------------------------------------------------------------- 👔 임원실 (이사부터): 출입 제한 · 냉장고 커피
	if office.execZone then
		local lastTold: { [Player]: number } = {}
		task.spawn(function()
			while true do
				task.wait(0.4)
				for player, d in data do
					local character = player.Character
					local root = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
					if character and root and d.profile.rank < SalaryConfig.EXEC_RANK and Employees.inExecRoom(root.Position) then
						-- 🚪 이사 미만은 문 앞 복도로 내보내요
						character:PivotTo(CFrame.new(office.execDoor + Vector3.new(0, 3, 0)))
						if os.clock() - (lastTold[player] or 0) > 4 then
							lastTold[player] = os.clock()
							remotes.Notify:FireClient(player, `🚪 임원실은 {Ranks[SalaryConfig.EXEC_RANK].name}부터 들어갈 수 있어요.`)
						end
					end
				end
			end
		end)
		local fridgePrompt = Instance.new("ProximityPrompt")
		fridgePrompt.ActionText = "커피 꺼내기"
		fridgePrompt.ObjectText = "🧊 임원 냉장고"
		fridgePrompt.RequiresLineOfSight = false
		fridgePrompt.MaxActivationDistance = 8
		fridgePrompt.Parent = office.execFridge
		fridgePrompt.Triggered:Connect(function(player)
			local d = data[player]
			if not d or d.fired then
				return
			end
			if d.profile.rank < SalaryConfig.EXEC_RANK then
				remotes.Notify:FireClient(player, "🧊 임원 전용 냉장고예요.")
				return
			end
			if daily(d).execCoffee then
				remotes.Notify:FireClient(player, "🧊 오늘 커피는 이미 꺼냈어요. (하루 한 번)")
				return
			end
			daily(d).execCoffee = true
			d.profile.bag = d.profile.bag or {}
			d.profile.bag.coffee = (d.profile.bag.coffee or 0) + 1
			publishBag(player, d)
			remotes.Notify:FireClient(player, "🥤 포장 커피를 꺼냈어요! 동료에게 [E] 말 걸기 → 간식 주기로 줄 수 있어요. (🎒 가방)")
		end)
	end

	---------------------------------------------------------------- 🎧 화상회의 (새 방식): 자막 → 돌발 상황 → 자막 → 지목 질문
	if not SalaryConfig.MEETING_OLD then
		local sessions: { [Player]: any } = {}
		local topicDeck = Deck.new(function()
			return #SalaryConfig.MeetingTopics
		end)
		local caseDeck = Deck.new(function()
			return #SalaryConfig.MeetingCases
		end)
		local nextId = 0
		local function send(player: Player, message: { [string]: any })
			remotes.Meeting:FireClient(player, message)
		end
		local function focusLeft(d: EmployeeData): number
			local used = daily(d).meetingMiss
			return math.max(0, SalaryConfig.MEETING_FOCUS - (if typeof(used) == "number" then used else 0))
		end
		local function reward(player: Player, d: EmployeeData, amount: number)
			if amount > 0 then
				d.today.meetingBonus = (d.today.meetingBonus or 0) + amount
				d.today.meetingCount = (d.today.meetingCount or 0) + 1
				publish(player, d)
			end
		end
		local function succeed(player: Player, d: EmployeeData, s: any, text: string, amount: number)
			s.event = nil
			s.streak += 1
			s.nextAt = os.clock() + 2
			reward(player, d, amount)
			if s.streak >= 5 then
				unlockAchievement(player, d, "video_pro")
				publishCollection(player, d)
			end
			send(player, { type = "result", ok = true, text = text, amount = amount, focus = focusLeft(d) })
		end
		local function fail(player: Player, d: EmployeeData, s: any, text: string)
			s.event = nil
			s.streak = 0
			s.nextAt = os.clock() + 2
			local today = daily(d)
			today.meetingMiss = (if typeof(today.meetingMiss) == "number" then today.meetingMiss else 0) + 1
			if focusLeft(d) > 0 then
				send(player, { type = "result", ok = false, text = text, amount = 0, focus = focusLeft(d) })
				return
			end
			-- 집중도를 다 잃었어요: 회의에서 쫓겨나고, 부장님이 찾아와요. 오늘은 회의 금지
			today.meetingBanned = true
			sessions[player] = nil
			d.suspicion = math.min(95, d.suspicion + SalaryConfig.MEETING_KICK_SUSPICION)
			adjustSpeed(player, d, "videoFail")
			d.returnUntil = nil
			d.deskAction = "work"
			boss:callTo(d.desk.behind)
			publish(player, d)
			send(player, { type = "kicked", text = `{text}\n😤 "{player.DisplayName} 씨, 회의 듣고 있습니까?" (의심도 +{SalaryConfig.MEETING_KICK_SUSPICION} · 오늘은 회의 금지)` })
		end
		-- 다음 장면으로: ① 자막 ② 자막 ③ 돌발 상황 ④ 자막 ⑤ 지목 질문 → 다음 주제
		local function advance(player: Player, d: EmployeeData, s: any)
			local now = os.clock()
			s.step += 1
			if s.step > 5 or not s.topic then
				if s.topic then
					s.topicsDone += 1
				end
				if s.topicsDone >= SalaryConfig.MEETING_TOPICS then
					-- 🎉 회의 끝: 끝까지 버틴 보너스를 주고 [일하기]로 돌려보내요
					sessions[player] = nil
					local finishPay = SalaryConfig.meetingPay(d.profile.rank, SalaryConfig.MEETING_FINISH_RATE)
					reward(player, d, finishPay)
					d.returnUntil = nil
					d.deskAction = "work"
					publish(player, d)
					local left = SalaryConfig.MEETING_DAILY - (if typeof(daily(d).meetings) == "number" then daily(d).meetings else 0)
					send(player, { type = "finished", text = `🎧 회의 끝! 수고하셨습니다. +{finishPay}원 (오늘 남은 회의 {math.max(0, left)}번)` })
					return
				end
				s.step = 1
				s.topic = SalaryConfig.MeetingTopics[topicDeck()]
				send(player, { type = "topic", title = s.topic.title, focus = focusLeft(d), index = s.topicsDone + 1, total = SalaryConfig.MEETING_TOPICS })
			end
			local topic = s.topic
			local rush = if s.rushed then 0.5 else 1
			if s.step == 1 or s.step == 2 or s.step == 4 then
				local line = topic.lines[if s.step == 4 then 3 else s.step]
				send(player, { type = "line", who = line[1], text = line[2] })
				s.nextAt = now + SalaryConfig.MEETING_LINE_SECONDS
			elseif s.step == 3 then
				nextId += 1
				if math.random() < 0.2 then
					-- 📺 딴 창 기회 (안 눌러도 돼요)
					s.event = { id = nextId, kind = "peek", deadline = now + 5 }
					send(player, { type = "event", id = nextId, kind = "peek", text = "📺 이사원이 길게 발표하는 중… 딴 창을 열 기회! (안 눌러도 돼요)", seconds = 5 })
				else
					s.rushed = false
					local case = SalaryConfig.MeetingCases[caseDeck()]
					local seconds = SalaryConfig.MEETING_PRESS_SECONDS * rush
					s.event = { id = nextId, kind = "press", button = case[2], deadline = now + seconds }
					send(player, { type = "event", id = nextId, kind = "press", text = (string.gsub(case[1], "{name}", player.DisplayName)), seconds = seconds })
				end
			else
				nextId += 1
				s.rushed = false
				local seconds = SalaryConfig.MEETING_QUIZ_SECONDS * rush
				local options = {
					{ key = "right", text = topic.right },
					{ key = "wrong", text = topic.wrong },
					{ key = "dodge", text = SalaryConfig.MeetingDodges[math.random(1, #SalaryConfig.MeetingDodges)] },
					{ key = "bold", text = SalaryConfig.MeetingBolds[math.random(1, #SalaryConfig.MeetingBolds)] },
				}
				for i = #options, 2, -1 do
					local j = math.random(1, i)
					options[i], options[j] = options[j], options[i]
				end
				local keys, texts = {}, {}
				for i, option in options do
					keys[i] = option.key
					texts[i] = option.text
				end
				s.event = { id = nextId, kind = "quiz", keys = keys, deadline = now + seconds }
				send(player, { type = "event", id = nextId, kind = "quiz", text = `😤 "{player.DisplayName} 씨, {topic.question}"`, options = texts, seconds = seconds })
			end
		end
		remotes.MeetingAct.OnServerEvent:Connect(function(player: Player, id: any, value: any)
			local d = data[player]
			local s = sessions[player]
			local event = s and s.event
			if not d or not s or not event or event.id ~= id or os.clock() > event.deadline then
				return
			end
			if event.kind == "peek" then
				if value == "peek" then
					s.event = nil
					s.rushed = true
					s.nextAt = os.clock() + 2
					local peekPay = SalaryConfig.meetingPay(d.profile.rank, SalaryConfig.MEETING_PEEK_RATE)
					reward(player, d, peekPay)
					send(player, { type = "result", ok = true, text = "📺 몰래 딴 창을 봤어요! 대신 다음 돌발 상황은 시간이 절반이에요.", amount = peekPay, focus = focusLeft(d) })
				end
			elseif event.kind == "press" then
				if value == event.button then
					succeed(player, d, s, "✅ 잘 넘겼어요!", SalaryConfig.meetingPay(d.profile.rank, SalaryConfig.MEETING_PRESS_RATE))
				elseif typeof(value) == "string" then
					fail(player, d, s, "😬 엉뚱한 버튼을 눌렀어요!")
				end
			elseif event.kind == "quiz" then
				local key = if typeof(value) == "number" then event.keys[value] else nil
				if key == "right" and event.bold then
					-- 🙋 나선 뒤 되물음까지 맞혔어요: 큰 보상, 대신 일을 떠맡아요
					d.workSeconds = math.max(0, d.workSeconds - SalaryConfig.MEETING_BOLD_WORK)
					succeed(player, d, s, `🙋 믿음직하게 일을 맡았어요! (오늘 업무 -{SalaryConfig.MEETING_BOLD_WORK}초)`, SalaryConfig.meetingPay(d.profile.rank, SalaryConfig.MEETING_BOLD_RATE))
				elseif key == "right" then
					local toeic = hasCert(d, "toeic")
					succeed(player, d, s, if toeic then "🎧 유창한 영어로 정확한 대답!" else "🎧 정확한 대답!", SalaryConfig.meetingPay(d.profile.rank, SalaryConfig.MEETING_QUIZ_RATE * (if toeic then 1.5 else 1)))
				elseif key == "bold" then
					-- 🙋 "제가 맡겠습니다!"는 질문을 피하는 길이 아니에요: 부장님이 바로 되물어요 (보기 둘, 시간 짧게)
					--   맞히면 큰 보상, 틀리면 실패 → 자막을 봤을 때만 노릴 수 있는 "판돈 올리기"
					local topic = s.topic
					nextId += 1
					local keys = if math.random() < 0.5 then { "right", "wrong" } else { "wrong", "right" }
					local texts = {}
					for i, optionKey in keys do
						texts[i] = if optionKey == "right" then topic.right else topic.wrong
					end
					s.event = { id = nextId, kind = "quiz", keys = keys, bold = true, deadline = os.clock() + SalaryConfig.MEETING_BOLD_SECONDS }
					send(player, { type = "event", id = nextId, kind = "quiz", text = `😤 "좋습니다! 그럼 맡을 사람이 정리해 봐요. {topic.question}"`, options = texts, seconds = SalaryConfig.MEETING_BOLD_SECONDS })
				elseif key == "dodge" then
					if math.random() < SalaryConfig.MEETING_DODGE_CHANCE then
						succeed(player, d, s, "😮‍💨 휴… 그냥 넘어갔어요.", 0)
					else
						fail(player, d, s, "😤 \"방금 다 말했는데요?\" 핑계가 안 통했어요!")
					end
				elseif key == "wrong" then
					fail(player, d, s, "😱 틀린 대답! 안 듣고 있던 게 들켰어요.")
				end
			end
		end)
		task.spawn(function()
			while true do
				task.wait(0.25)
				local now = os.clock()
				for player, d in data do
					local active = d.state == "video" and dayCycle.phase == "work" and not d.fired and daily(d).halfday ~= true and daily(d).meetingBanned ~= true
					local s = sessions[player]
					if active and not s then
						local today = daily(d)
						today.meetings = (if typeof(today.meetings) == "number" then today.meetings else 0) + 1 -- (들어가는 순간 한 번으로 쳐요)
						sessions[player] = { step = 5, topic = nil, topicsDone = 0, nextAt = now + 1.5, streak = 0, rushed = false, event = nil }
						send(player, { type = "open", focus = focusLeft(d) })
					elseif not active and s then
						sessions[player] = nil
						send(player, { type = "end" })
					elseif s then
						if s.event then
							if now > s.event.deadline then
								if s.event.kind == "peek" then
									s.event = nil
									s.nextAt = now + 0.5
									send(player, { type = "result", ok = true, text = "", amount = 0, focus = focusLeft(d) })
								else
									fail(player, d, s, "⏰ 반응이 늦었어요!")
								end
							end
						elseif now >= s.nextAt then
							advance(player, d, s)
						end
					end
				end
			end
		end)
		Players.PlayerRemoving:Connect(function(player)
			sessions[player] = nil
		end)
	end

	---------------------------------------------------------------- 📺 웹툰: 읽은 화 기록 · 완독 보너스
	do
		local reading: { [Player]: { series: string, episode: number, startedAt: number } } = {}
		local allowWebtoon = RateLimit.new(0.3)
		local function findSeries(seriesId: any)
			for _, series in SalaryConfig.Webtoons do
				if series.id == seriesId then
					return series
				end
			end
			return nil
		end
		-- 화면에 보낼 진행 상황: 작품별로 몇 화까지 봤나 + 오늘 새로 볼 수 있는 화 수
		local function progress(d: EmployeeData)
			local used = daily(d).webtoonNew
			return {
				read = d.profile.webtoons,
				newLeft = math.max(0, SalaryConfig.WEBTOON_DAILY_NEW - (if typeof(used) == "number" then used else 0)),
			}
		end
		remotes.Webtoon.OnServerInvoke = function(player: Player, action: any, seriesId: any, episode: any)
			local d = data[player]
			if not d or d.fired then
				return { ok = false }
			end
			if action == "list" then
				return { ok = true, progress = progress(d) } -- (목록은 연타 제한 없이: 완독 직후에 바로 다시 불러요)
			end
			if not allowWebtoon(player) then
				return { ok = false, message = "잠시 후 다시 눌러 주세요." }
			end
			local series = findSeries(seriesId)
			if not series or typeof(episode) ~= "number" or not series.episodes[episode] then
				return { ok = false, message = "없는 화예요." }
			end
			local seen = d.profile.webtoons[series.id] or 0
			if action == "start" then
				if episode > seen + 1 then
					return { ok = false, message = "📺 앞의 화부터 봐야 해요." }
				end
				if episode == seen + 1 and progress(d).newLeft <= 0 then
					return { ok = false, message = "📺 오늘 새 화는 다 봤어요. 다음 화는 내일! (본 화는 다시 볼 수 있어요)" }
				end
				reading[player] = { series = series.id, episode = episode, startedAt = os.clock() }
				return { ok = true }
			elseif action == "finish" then
				local now = reading[player]
				reading[player] = nil
				local panels = #series.episodes[episode].panels
				if not now or now.series ~= series.id or now.episode ~= episode or d.state ~= "webtoon"
					or os.clock() - now.startedAt < panels * SalaryConfig.WEBTOON_PANEL_SECONDS - 1
				then
					return { ok = false, message = "📺 끝까지 못 봤어요. 처음부터 다시!" }
				end
				if episode ~= seen + 1 then
					return { ok = true, bonus = 0, progress = progress(d) } -- (다시 본 화: 보너스 없음)
				end
				local today = daily(d)
				local used = if typeof(today.webtoonNew) == "number" then today.webtoonNew else 0
				if used >= SalaryConfig.WEBTOON_DAILY_NEW then
					return { ok = false, message = "📺 오늘 새 화는 다 봤어요. 다음 화는 내일!" }
				end
				today.webtoonNew = used + 1
				d.profile.webtoons[series.id] = episode
				d.today.webtoonBonus = (d.today.webtoonBonus or 0) + SalaryConfig.WEBTOON_BONUS
				d.today.webtoonCount = (d.today.webtoonCount or 0) + 1
				remotes.Bonus:FireClient(player, `📺 {series.title} {episode}화 완독!`, SalaryConfig.WEBTOON_BONUS)
				publish(player, d)
				return { ok = true, bonus = SalaryConfig.WEBTOON_BONUS, progress = progress(d) }
			end
			return { ok = false }
		end
		Players.PlayerRemoving:Connect(function(player)
			reading[player] = nil
		end)
	end

	---------------------------------------------------------------- 📅 연차 휴가: 신청·취소
	do
		local allowLeave = RateLimit.new(1)
		remotes.Leave.OnServerInvoke = function(player: Player, action: any)
			local d = data[player]
			if not d then
				return { ok = false }
			end
			local profile = d.profile
			if action == "status" then
				return { ok = true }
			end
			if not allowLeave(player) then
				return { ok = false, message = "잠시 후 다시 시도해 주세요." }
			end
			if action == "cancel" then
				if not leaveUpcoming(d) then
					return { ok = false, message = "📅 취소할 휴가가 없어요. (휴가 날 아침 출근 전까지만 취소할 수 있어요)" }
				end
				profile.leaveBooked = 0
				profile.leaveDays = math.min(SalaryConfig.LEAVE_MAX, (profile.leaveDays or 0) + 1)
				publish(player, d)
				return { ok = true, message = "📅 휴가를 취소했어요. 연차는 돌려받았어요." }
			end
			if action ~= "book" then
				return { ok = false }
			end
			if d.fired then
				return { ok = false, message = "📅 지금은 휴가를 쓸 수 없어요." }
			end
			if dayCycle.waiting then
				return { ok = false, message = "📅 휴가는 전날 신청해야 해요. (오늘 근무 중이나 퇴근 뒤에)" }
			end
			if (profile.leaveDays or 0) <= 0 then
				return { ok = false, message = `📅 연차가 없어요. 출근 {SalaryConfig.leaveEvery(profile.rank)}일마다 1일씩 생겨요.` }
			end
			if leaveUpcoming(d) then
				return { ok = false, message = "📅 내일 휴가는 이미 신청했어요." }
			end
			if leaveNow(d) then
				return { ok = false, message = "📅 이틀 연속 휴가는 안 돼요. 하루는 출근해야 해요." }
			end
			if profile.warnings >= SalaryConfig.MAX_WARNINGS - 1 then
				return { ok = false, message = "😤 \"경고가 그렇게 쌓였는데 휴가를?\" 부장님이 결재를 안 해 줘요. (경고가 줄면 다시)" }
			end
			-- 내일이 무슨 요일인가 (오늘 정산이 끝났어도 근무일 번호는 아직 오늘이에요)
			local tomorrow = SalaryConfig.Weekdays[dayCycle.day % #SalaryConfig.Weekdays + 1]
			if tomorrow.name == "금요일" then
				return { ok = false, message = "📅 금요일은 인사평가 발표 날이라 휴가를 쓸 수 없어요." }
			end
			profile.leaveBooked = profile.stats.days + (if d.today.settled then 0 else 1)
			profile.leaveDays -= 1
			publish(player, d)
			task.spawn(save, player, d)
			return { ok = true, message = `🏖️ 내일({tomorrow.name}) 휴가 신청 완료! 출근 안 해도 되고 기본급은 그대로예요. (남은 연차 {profile.leaveDays}일)` }
		end
	end

	---------------------------------------------------------------- 🖋️ 결재 서류 (이사부터)
	do
		-- 오늘의 서류 묶음 (하루에 한 번 뽑아요. 나갔다 들어와도 그대로)
		local function docsOf(d: EmployeeData): { any }
			local today = daily(d)
			if typeof(today.approvals) ~= "table" then
				local docs = {}
				local normal, traps = {}, {}
				local usedTitles: { [string]: boolean } = {}
				for index, doc in SalaryConfig.ApprovalDocs do
					table.insert(if doc.trap then traps else normal, index)
				end
				for _ = 1, SalaryConfig.APPROVAL_DAILY do
					local pool = if math.random() < SalaryConfig.APPROVAL_TRAP_CHANCE and #traps > 0 then traps else normal
					if #pool == 0 then
						pool = if #normal > 0 then normal else traps
					end
					-- (같은 제목이 하루에 두 번 나오지 않게)
					local pickAt = math.random(1, #pool)
					for _ = 1, 12 do
						if not usedTitles[SalaryConfig.ApprovalDocs[pool[pickAt]].title] then
							break
						end
						pickAt = math.random(1, #pool)
					end
					local id = table.remove(pool, pickAt)
					usedTitles[SalaryConfig.ApprovalDocs[id].title] = true
					table.insert(docs, { id = id })
				end
				today.approvals = docs
			end
			return today.approvals
		end
		-- 화면에 보낼 모양 (읽기 전에는 내용을 안 보내요)
		local function view(d: EmployeeData)
			local rows = {}
			for index, doc in docsOf(d) do
				local info = SalaryConfig.ApprovalDocs[doc.id]
				rows[index] = { title = info.title, from = info.from, read = doc.read == true, done = doc.done, body = if doc.read or doc.done then info.body else nil }
			end
			return rows
		end
		local allowApproval = RateLimit.new(0.3)
		remotes.Approval.OnServerInvoke = function(player: Player, action: any, index: any)
			local d = data[player]
			if not d or d.fired or not allowApproval(player) then
				return { ok = false, message = "잠시 후 다시 시도해 주세요." }
			end
			if d.profile.rank < SalaryConfig.APPROVAL_RANK then
				return { ok = false, message = `🖋️ 결재는 {Ranks[SalaryConfig.APPROVAL_RANK].name}부터 할 수 있어요.` }
			end
			-- (내 자리 또는 👔 임원실 의자에 앉아서)
			local humanoid = player.Character and player.Character:FindFirstChildOfClass("Humanoid")
			local onExecSeat = humanoid ~= nil and humanoid.SeatPart ~= nil and humanoid.SeatPart.Name == "ExecSeat"
			if dayCycle.phase ~= "work" or not (isSeated(player, d) or onExecSeat) then
				return { ok = false, message = "🖋️ 결재는 근무 시간에 내 자리나 임원실 의자에 앉아서 해요." }
			end
			if action == "list" then
				return { ok = true, docs = view(d), total = d.today.approvalBonus or 0 }
			end
			local doc = if typeof(index) == "number" then docsOf(d)[index] else nil
			if not doc or doc.done then
				return { ok = false, message = "이미 처리한 서류예요.", docs = view(d) }
			end
			local info = SalaryConfig.ApprovalDocs[doc.id]
			if action == "read" then
				doc.read = true
				doc.readAt = os.clock()
				return { ok = true, docs = view(d), total = d.today.approvalBonus or 0 }
			end
			if action ~= "approve" and action ~= "reject" and action ~= "stamp" then
				return { ok = false, message = "알 수 없는 요청이에요." }
			end
			if action ~= "stamp" and (not doc.read or os.clock() - (doc.readAt or 0) < SalaryConfig.APPROVAL_READ_SECONDS - 0.5) then
				return { ok = false, message = "🔍 아직 읽는 중이에요." }
			end
			local target = SalaryConfig.dailyTarget(d.profile.rank)
			local approved = action ~= "reject"
			local amount, message, good = 0, "", true
			if info.trap and approved then
				amount = -math.floor(target * SalaryConfig.APPROVAL_TRAP_RATE)
				good = false
				message = `😱 함정 서류였어요! ({info.clue or "수상한 내용"}) 회사에 손해를 끼쳤어요.`
				adjustSpeed(player, d, "approval", false, SalaryConfig.APPROVAL_TRAP_SPEED, "🖋️ 이상한 결재")
			elseif info.trap then
				amount = math.floor(target * SalaryConfig.APPROVAL_CATCH_RATE)
				message = `🕵️ 함정 서류를 걸러 냈어요! ({info.clue or "수상한 내용"})`
			elseif approved then
				amount = math.floor(target * SalaryConfig.APPROVAL_OK_RATE)
				message = if action == "stamp" then "🖋️ 쾅! 다행히 멀쩡한 서류였어요." else "✅ 문제없는 서류예요. 승인!"
			else
				good = false
				message = "🤔 멀쩡한 서류를 반려했어요. 실적은 없어요."
			end
			doc.done = if approved then "ok" else "no"
			d.today.approvalBonus = (d.today.approvalBonus or 0) + amount
			d.today.approvalCount = (d.today.approvalCount or 0) + 1
			publish(player, d)
			return { ok = true, docs = view(d), result = { message = message, amount = amount, good = good }, total = d.today.approvalBonus }
		end
		-- 아침에 한 번 알려 줘요 (🔔 알림함에만: 화면을 가리지 않게)
		dayCycle:on("dayStart", function()
			for player, d in data do
				if d.profile.rank >= SalaryConfig.APPROVAL_RANK and not d.fired then
					pushNotice(player, "🖋️", `오늘의 결재 서류 {SalaryConfig.APPROVAL_DAILY}건이 올라왔어요. (메뉴 🖋️, 자리에 앉아서)`, "approval")
				end
			end
		end)
	end

	---------------------------------------------------------------- 📮 사표: 🏝️ 조기 은퇴 엔딩 + 🔁 재입사
	-- 재입사: 직급·경력·통장·경고·주식은 처음부터. 도감·꾸미기·출근룩·인형·사무용품·자격증·친밀도·체력은 그대로.
	local function rebirth(player: Player, d: EmployeeData)
		local profile = d.profile
		profile.rebirths += 1
		profile.rank = 1
		profile.xp = 0
		profile.money = 0
		profile.warnings = 0
		profile.unsettled = 0
		profile.stocks = {}
		profile.stockCost = {}
		unlockAchievement(player, d, "rebirth")
		pushNotice(player, "🔁", `{profile.rebirths + 1}회차 인턴으로 재입사했어요. 농땡이 수입 +{math.floor((SalaryConfig.rebirthBonus(profile.rebirths) - 1) * 100 + 0.5)}%`, "ending")
		publishCollection(player, d)
		publish(player, d)
		task.spawn(save, player, d)
	end
	local allowRetire = RateLimit.new(3)
	remotes.Retire.OnServerInvoke = function(player: Player, action: any)
		local d = data[player]
		if not d or not allowRetire(player) then
			return { ok = false, message = "잠시 후 다시 시도해 주세요." }
		end
		if d.fired or d.moving then
			return { ok = false, message = "지금은 사표를 낼 수 없어요." }
		end
		if not dayCycle.waiting then
			return { ok = false, message = "📮 사표는 아침 출근 전에만 낼 수 있어요. (퇴근하고 다음 날 아침에)" }
		end
		local profile = d.profile
		local snapshot = {
			id = "retire",
			days = profile.stats.days,
			caught = profile.stats.caught,
			nearMiss = profile.stats.nearMiss,
			fired = profile.stats.fired,
			money = math.floor(profile.money),
			rankName = Ranks[profile.rank].name,
		}
		if action == "retire" then
			if profile.money < SalaryConfig.RETIRE_MONEY then
				return { ok = false, message = `🏝️ 은퇴 자금이 모자라요. (통장 {SalaryConfig.RETIRE_MONEY}원 필요)` }
			end
			if not profile.endings.retire then
				profile.endings.retire = profile.stats.days
			end
			unlockAchievement(player, d, "ending_retire")
			pushNotice(player, "🏝️", "사표를 냈어요! 엔딩 \"조기 은퇴\"를 봤어요.", "ending")
		elseif action == "handover" then
			if profile.rank < #Ranks or not profile.endings.legend then
				return { ok = false, message = "👑 사장이 된 뒤에만 회사를 물려줄 수 있어요." }
			end
			snapshot.id = "handover"
		else
			return { ok = false, message = "알 수 없는 요청이에요." }
		end
		rebirth(player, d)
		snapshot.rebirths = profile.rebirths
		snapshot.bonusPercent = math.floor((SalaryConfig.rebirthBonus(profile.rebirths) - 1) * 100 + 0.5)
		return { ok = true, ending = snapshot }
	end

	remotes.MoveCompany.OnServerEvent:Connect(function(player)
		if not allowMove(player) then
			return
		end
		local d = data[player]
		if not d then
			return
		end
		if SalaryConfig.companyForRank(d.profile.rank).id == office.companyId then
			remotes.Notify:FireClient(player, "🏢 이미 지금 회사에 다니고 있어요.")
			return
		end
		moveCompany(player, d)
	end)

	---------------------------------------------------------------- 🏢 출근하기
	-- 하루가 시작되기 전, 모두 [출근하기]를 누를 때까지 기다려요.
	-- 여럿이면: 누군가 누른 뒤 CLOCKIN_WAIT초가 지나면 나머지를 기다리지 않아요 (자리 비운 사람 때문에 멈추지 않게)
	dayCycle.readyGate = function()
		for player, d in data do
			d.ready = false
			d.commuteWalk = false -- 🚏 걸어서 출근을 골랐나 (안 고르면 바로 자리로: 자리 비운 사람이 지각하지 않게)
			player:SetAttribute("ClockedIn", false)
			player:SetAttribute("ClockInWalk", false)
		end
		local firstReadyAt: number? = nil
		while true do
			task.wait(0.25)
			local total, ready = 0, 0
			for _, d in data do
				total += 1
				if d.ready or onLeave(d) then -- (📅 휴가인 사람은 출근을 안 기다려요)
					ready += 1
				end
			end
			ReplicatedStorage:SetAttribute("ClockInCount", `{ready}/{total}`)
			if total > 0 and ready == total then
				break
			end
			if ready > 0 then
				firstReadyAt = firstReadyAt or os.clock()
				ReplicatedStorage:SetAttribute("ClockInLeft", math.max(0, math.ceil(SalaryConfig.CLOCKIN_WAIT - (os.clock() - (firstReadyAt :: number)))))
				if os.clock() - (firstReadyAt :: number) >= SalaryConfig.CLOCKIN_WAIT then
					break
				end
			else
				firstReadyAt = nil
				ReplicatedStorage:SetAttribute("ClockInLeft", -1)
			end
		end
		ReplicatedStorage:SetAttribute("ClockInLeft", -1)
		-- 🚏 한 명이라도 걸어서 출근하면 오늘은 8시 30분에 시작해요 (바로 자리로 간 사람은 9시까지 여유 있게 앉아 있어요)
		local anyWalk = false
		for _, d in data do
			if onLeave(d) then
				d.commuteWalk = false -- (📅 휴가인 사람은 출근길이 없어요: 어제 고른 "걸어서 출근"이 남아 있지 않게)
			end
			anyWalk = anyWalk or d.commuteWalk == true
		end
		dayCycle.earlyStart = anyWalk and office.commuteSpawn ~= nil
	end
	remotes.ClockIn.OnServerEvent:Connect(function(player, mode)
		local d = data[player]
		if d and dayCycle.waiting then
			d.commuteWalk = mode == "walk"
			player:SetAttribute("ClockInWalk", d.commuteWalk)
			-- 📦 내 회사에 다니다가 진급/좌천으로 회사가 바뀌었으면 → 출근할 때 새 회사로 이동
			-- (친구를 따라 다른 회사 서버에 온 경우는 그대로 같이 일해요)
			-- (해고로 직급이 내려간 다음 날도 출근 전엔 아직 fired 표시가 남아 있어서 fired는 보지 않아요 · 스튜디오는 텔레포트가 안 돼서 건너뛰어요)
			if d.homeOffice and not RunService:IsStudio() and SalaryConfig.companyForRank(d.profile.rank).id ~= office.companyId then
				if allowMove(player) and moveCompany(player, d) then
					return
				end
			end
			if d.moving then
				return
			end
			d.ready = true
			player:SetAttribute("ClockedIn", true)
		end
	end)

	---------------------------------------------------------------- 🌸 워크숍
	events.canJoinWorkshop = function(player: Player): boolean
		local d = data[player]
		return d ~= nil and not d.fired
	end
	events.onWorkshopFinish = function(player: Player, place: number)
		local d = data[player]
		if not d then
			return
		end
		local bonus = SalaryConfig.WORKSHOP_BONUS + (if place == 1 then SalaryConfig.WORKSHOP_FIRST_BONUS else 0)
		d.today.eventBonus += bonus
		remotes.Bonus:FireClient(player, if place == 1 then "🌸 무궁화 1등!" else `🌸 골인! ({place}등)`, bonus)
		if place == 1 then
			adjustSpeed(player, d, "workshopWin")
			unlockAchievement(player, d, "workshop_winner")
			publishCollection(player, d)
		end
	end

	---------------------------------------------------------------- 🏙️ 눈치 스트리트 가게에서 사기 (Street 모듈이 불러요)
	-- 🎒 수면제 커피 만들기: 포장 커피 1 + 수면제 1 → 수면제 커피 1
	remotes.Craft.OnServerInvoke = function(player: Player, recipe: any): (boolean, string)
		local d = data[player]
		if not d or d.fired or recipe ~= "sleepCoffee" then
			return false, "지금은 만들 수 없어요."
		end
		local bag = d.profile.bag or {}
		d.profile.bag = bag
		if (bag.coffee or 0) < 1 or (bag.pill or 0) < 1 then
			return false, "🥤 포장 커피 1개와 💊 수면제 1개가 필요해요."
		end
		if (bag.sleepCoffee or 0) >= SalaryConfig.BAG_MAX then
			return false, `😴 수면제 커피는 {SalaryConfig.BAG_MAX}개까지만 들고 다닐 수 있어요!`
		end
		bag.coffee = if bag.coffee > 1 then bag.coffee - 1 else nil
		bag.pill = if bag.pill > 1 then bag.pill - 1 else nil
		bag.sleepCoffee = (bag.sleepCoffee or 0) + 1
		publishBag(player, d)
		task.spawn(save, player, d)
		return true, "😴 수면제 커피 완성! 부장님께 [E]로 드려 보세요…"
	end

	function Employees.buyStreet(player: Player, shopId: string, itemId: string): (boolean, string)
		local d = data[player]
		local item = SalaryConfig.getStreetItem(shopId, itemId)
		if not d or d.fired or not item then
			return false, "지금은 살 수 없어요."
		end
		if item.days and not table.find(item.days, dayCycle:weekday().name) then
			return false, `{item.emoji} {item.name}은(는) 오늘 메뉴가 아니에요.`
		end
		if SalaryConfig.StreetShops[shopId].lunchOnly and dayCycle.phase ~= "lunch" then
			return false, `🚚 점심시간({SalaryConfig.clockText(SalaryConfig.LUNCH_START)}~{SalaryConfig.clockText(SalaryConfig.LUNCH_END)})에만 팔아요!`
		end
		-- 🔒 직급 제한 (가게 전체 또는 물건 하나)
		local needRank = math.max(SalaryConfig.StreetShops[shopId].minRank or 1, item.minRank or 1)
		if d.profile.rank < needRank then
			return false, `🔒 {Ranks[needRank].name}부터 살 수 있어요.`
		end
		-- 💳 법인카드 (과장부터): 오늘 카페·식당에서 처음 사는 것은 회사 돈으로
		local corpCard = d.profile.rank >= SalaryConfig.CORP_CARD_RANK and SalaryConfig.CORP_CARD_SHOPS[shopId] == true and not daily(d).corpCard
		local price = if corpCard then 0 else item.price
		if d.profile.money < price then
			broke(player, price)
			return false, `통장 잔고가 부족해요. 😢 ({price}원 필요)`
		end
		if item.bag then
			d.profile.bag = d.profile.bag or {}
			if (d.profile.bag[item.bag] or 0) >= SalaryConfig.BAG_MAX then
				return false, `{item.emoji} {item.name}은(는) {SalaryConfig.BAG_MAX}개까지만 들고 다닐 수 있어요!`
			end
			d.profile.bag[item.bag] = (d.profile.bag[item.bag] or 0) + 1
			publishBag(player, d)
		elseif item.gift then
			if d.heldGift then
				return false, "🎁 선물은 한 번에 하나만!"
			end
			d.heldGift = item.id
		elseif item.snack then
			if d.heldSnack then
				return false, "🍪 들고 있는 간식부터 먹어요! (한 번에 하나만)"
			end
			d.heldSnack = { id = item.snack, progress = 0 }
		else
			if d.buffs[item.id] then
				return false, if item.food then `{item.emoji} 오늘은 이미 먹었어요! 내일 또 와요.` else `{item.emoji} 오늘은 이미 마셨어요! 내일 또 와요.`
			end
			d.buffs[item.id] = true
			if item.id == "burger" then
				d.suspicion = math.max(0, d.suspicion - SalaryConfig.BURGER_SUSPICION) -- 🍔 먹는 순간 의심도 -
			end
			unlockAchievement(player, d, "street_cafe")
			publishCollection(player, d)
		end
		d.profile.money -= price
		if corpCard then
			daily(d).corpCard = true
			player:SetAttribute("CorpCard", false)
		end
		publish(player, d)
		task.spawn(save, player, d)
		if corpCard then
			return true, `💳 법인카드로 결제! {item.emoji} {item.name} 무료 (오늘 한 번)`
		end
		if item.bag then
			return true, `{item.emoji} {item.name} 구매! 🎒 소지품에 넣었어요`
		end
		if item.gift then
			return true, `{item.emoji} {item.name} 포장 완료! 부장님께 [E]`
		end
		if item.snack then
			return true, `{item.emoji} {item.name} 포장 완료! 자리에서 [8]`
		end
		return true, if item.food then `{item.emoji} {item.name} 냠냠! {item.description}` else `{item.emoji} {item.name} 꿀꺽! {item.description}`
	end

	---------------------------------------------------------------- 🧸 인형뽑기 (Claw 모듈이 불러요)
	function Employees.chargeClaw(player: Player, price: number): (boolean, string)
		local d = data[player]
		if not d or d.fired then
			return false, "지금은 할 수 없어요."
		end
		if d.profile.money < price then
			broke(player, price)
			return false, `통장 잔고가 부족해요. 😢 ({price}원 필요)`
		end
		d.profile.money -= price
		publish(player, d)
		return true, ""
	end

	function Employees.givePlush(player: Player, plushId: string)
		local d = data[player]
		local plush = SalaryConfig.getPlush(plushId)
		if not d or not plush then
			return
		end
		d.profile.plushies[plushId] = (d.profile.plushies[plushId] or 0) + 1
		unlockAchievement(player, d, "first_plush")
		if plush.rarity == "legend" then
			unlockAchievement(player, d, "legend_plush")
		end
		if plushId == "dragon" then
			unlockAchievement(player, d, "dragon_plush")
		end
		local all = true
		for _, info in SalaryConfig.Plushies do
			if not d.profile.plushies[info.id] then
				all = false
			end
		end
		if all then
			unlockAchievement(player, d, "plush_all")
		end
		publishCollection(player, d)
		publishPlushies(player, d)
		task.spawn(save, player, d)
	end

	---------------------------------------------------------------- 🕹️ 오락실 (Arcade 모듈이 불러요)
	-- 점수 → 티켓 지급, 최고 기록 갱신. (최고 점수, 새 기록인지) 를 돌려줘요
	function Employees.rewardArcade(player: Player, gameId: string, score: number, tickets: number): (number, boolean)
		local d = data[player]
		if not d then
			return score, false
		end
		local profile = d.profile
		profile.tickets += tickets
		local best = profile.arcadeBest[gameId] or 0
		local isBest = score > best
		if isBest then
			profile.arcadeBest[gameId] = score
			best = score
		end
		unlockAchievement(player, d, "arcade_first")
		if (gameId == "mole" and score >= 30) or (gameId == "memory" and score >= 24) then
			unlockAchievement(player, d, "arcade_champ")
		end
		publishCollection(player, d)
		publishPlushies(player, d)
		task.spawn(save, player, d)
		return best, isBest
	end

	---------------------------------------------------------------- 🎡 돌림판 / 🎯 풍선 다트 (Wheel, Dart 모듈이 불러요)
	-- 🎡 돌림판 베팅 취소 → 건 돈 그대로 돌려주기
	function Employees.refundMoney(player: Player, amount: number)
		local d = data[player]
		if d then
			d.profile.money += amount
			publish(player, d)
		end
	end

	-- 📱 폰 게임 농땡이 중인가? (내 자리에 앉아서 [폰 게임]을 고른 상태)
	function Employees.isPhoneGaming(player: Player): boolean
		local d = data[player]
		return d ~= nil
			and not d.fired
			and dayCycle.phase ~= "offwork"
			and d.deskAction == "phone"
			and d.returnUntil == nil
			and isSeated(player, d)
	end

	-- 지금 직급 번호 (없으면 1)
	function Employees.rankOf(player: Player): number
		local d = data[player]
		return if d then d.profile.rank else 1
	end

	-- 📱 폰 게임 상태: "playing" 게임 중 / "returning" 내가 일하기를 눌러 복귀 중 / "off" 적발·자리 이탈 등
	function Employees.phoneGameStatus(player: Player): string
		local d = data[player]
		if not d or d.fired or d.deskAction ~= "phone" or not isSeated(player, d) then
			return "off"
		end
		if dayCycle.phase == "offwork" then
			return "returning" -- 🕕 퇴근 시간: 하던 판은 자동 스톱 (돈을 잃지 않게)
		end
		return if d.returnUntil then "returning" else "playing"
	end

	-- 🧩 도형 맞추기 상금 (하루 SHAPES_DAILY_PRIZES번까지) → (준 돈, 오늘 남은 횟수)
	function Employees.payShapes(player: Player, amount: number): (number, number)
		local d = data[player]
		if not d then
			return 0, 0
		end
		local used = daily(d).shapesPrizes or 0
		if used >= SalaryConfig.SHAPES_DAILY_PRIZES then
			return 0, 0
		end
		daily(d).shapesPrizes = used + 1
		d.profile.money += amount
		publish(player, d)
		task.spawn(save, player, d)
		return amount, SalaryConfig.SHAPES_DAILY_PRIZES - daily(d).shapesPrizes
	end

	-- ⚾ 숫자 야구 상금 (하루 BASEBALL_DAILY_PRIZES번까지) → (준 돈, 오늘 남은 횟수)
	function Employees.payBaseball(player: Player, amount: number): (number, number)
		local d = data[player]
		if not d then
			return 0, 0
		end
		local used = daily(d).baseballPrizes or 0
		if used >= SalaryConfig.BASEBALL_DAILY_PRIZES then
			return 0, 0
		end
		daily(d).baseballPrizes = used + 1
		d.profile.money += amount
		publish(player, d)
		task.spawn(save, player, d)
		return amount, SalaryConfig.BASEBALL_DAILY_PRIZES - daily(d).baseballPrizes
	end

	-- 💣 폰 게임 당첨금 → 통장으로 바로 (도박이라 경력·실적 목표에는 안 들어가요)
	function Employees.payPhoneGame(player: Player, amount: number, multiplier: number)
		local d = data[player]
		if not d or amount <= 0 then
			return
		end
		d.profile.money += amount
		if multiplier >= 10 then
			for _, other in Players:GetPlayers() do
				remotes.Notify:FireClient(other, `💣 {player.DisplayName} 님이 지뢰 피하기 x{string.format("%.1f", multiplier)} 대박! +{amount}원`)
			end
		end
		publish(player, d)
		task.spawn(save, player, d)
	end

	function Employees.payWheel(player: Player, amount: number, number: number)
		local d = data[player]
		if not d then
			return
		end
		d.profile.money += amount -- 도박 당첨금은 경력(승진)에는 안 들어가요
		if number == 20 then
			unlockAchievement(player, d, "wheel_20")
			publishCollection(player, d)
			for _, other in Players:GetPlayers() do
				remotes.Notify:FireClient(other, `🎡 {player.DisplayName} 님이 돌림판 20 대박! +{amount}원`)
			end
		end
		publish(player, d)
		task.spawn(save, player, d)
	end

	-- 🎯 풍선 다트: 터뜨린 풍선 경품을 지급 → 화면에 보여 줄 이름들 (같은 순서)
	--   prizeIds 예) { "won300" } / { "jackpot" } / { "legend" } (꽝은 빈 이름)
	function Employees.dartPrize(player: Player, prizeIds: { string }): { string }
		local names = {}
		local d = data[player]
		if not d then
			return names
		end
		local money, tickets, gotPlush = 0, 0, false
		for i, prizeId in prizeIds do
			local info = SalaryConfig.getDartPrize(prizeId)
			names[i] = ""
			if prizeId == "legend" then
				local legends = {}
				for _, plush in SalaryConfig.Plushies do
					if plush.rarity == "legend" then
						table.insert(legends, plush)
					end
				end
				local plush = legends[math.random(1, #legends)]
				Employees.givePlush(player, plush.id)
				unlockAchievement(player, d, "dart_legend")
				gotPlush = true
				names[i] = `🌟 전설 인형 {plush.emoji} {plush.name}!!`
			elseif info and info.money then
				money += info.money
				names[i] = info.name
				if info.jackpot then
					for _, other in Players:GetPlayers() do
						remotes.Notify:FireClient(other, `🎯 {player.DisplayName} 님이 풍선 다트 대박 풍선을 터뜨렸어요! +{info.money}원`)
					end
				end
			elseif info and info.tickets then
				tickets += info.tickets
				names[i] = info.name
			elseif info and info.plush then
				local plush = SalaryConfig.rollClawPlush()
				Employees.givePlush(player, plush.id)
				gotPlush = true
				names[i] = `🧸 {plush.emoji} {plush.name}`
			end
		end
		if money > 0 then
			d.profile.money += money -- 도박 당첨금이라 경력(승진)에는 안 들어가요
			publish(player, d)
		end
		if tickets > 0 then
			d.profile.tickets += tickets
			publishPlushies(player, d)
		end
		if gotPlush then
			publishCollection(player, d) -- (인형은 givePlush가 저장해요. 🏆 전설 업적도 바로 보이게)
		end
		if money > 0 or tickets > 0 then
			task.spawn(save, player, d)
		end
		return names
	end

	-- 🎟️ 경품 교환
	function Employees.exchangeArcade(player: Player, prizeId: string): (boolean, string)
		local d = data[player]
		local prize = nil
		for _, info in SalaryConfig.ArcadePrizes do
			if info.id == prizeId then
				prize = info
			end
		end
		if not d or not prize then
			return false, "없는 경품이에요."
		end
		if d.profile.tickets < prize.tickets then
			return false, `🎟️ 티켓이 부족해요. ({prize.tickets}장 필요, 지금 {d.profile.tickets}장)`
		end
		local message = ""
		if prize.id == "coffee" then
			if d.buffs.americano then
				return false, "☕ 오늘은 이미 아메리카노를 마셨어요!"
			end
			d.buffs.americano = true
			message = "☕ 아메리카노 꿀꺽! 오늘 업무 시간이 1.3배 빨리 채워져요"
		elseif prize.id == "plush" then
			local plush = SalaryConfig.rollClawPlush()
			d.profile.tickets -= prize.tickets
			Employees.givePlush(player, plush.id)
			return true, `🧸 {plush.emoji} {plush.name} 획득!`
		elseif prize.id == "dragon" then
			d.profile.tickets -= prize.tickets
			Employees.givePlush(player, "dragon")
			return true, "🐲 용용이 입양 완료! 🧸 버튼에서 책상에 진열해 보세요"
		end
		d.profile.tickets -= prize.tickets
		publishPlushies(player, d)
		publish(player, d)
		task.spawn(save, player, d)
		return true, message
	end

	-- 책상 진열 켜기/끄기 (가진 인형만, 최대 3개)
	remotes.SetDeskPlush.OnServerEvent:Connect(function(player, plushId)
		local d = data[player]
		if not d or not allowDeskPlush(player) or typeof(plushId) ~= "string" then
			return
		end
		if not SalaryConfig.getPlush(plushId) or not d.profile.plushies[plushId] then
			return
		end
		local list = d.profile.deskPlushies
		local index = table.find(list, plushId)
		if index then
			table.remove(list, index)
		elseif #list < SalaryConfig.DESK_PLUSH_MAX then
			table.insert(list, plushId)
		else
			remotes.Notify:FireClient(player, `🧸 책상엔 {SalaryConfig.DESK_PLUSH_MAX}개까지!`)
			return
		end
		buildDeskPlushies(d)
		publishPlushies(player, d)
		task.spawn(save, player, d)
	end)

	---------------------------------------------------------------- 🐱 사무실 고양이 (Cat 모듈이 불러요)
	Employees.catHooks = {
		-- [E] 쓰다듬기: 의심도 감소 (사람마다 쿨타임)
		pet = function(player: Player): boolean
			local d = data[player]
			if not d then
				return false
			end
			local now = os.clock()
			if now < d.petCooldown then
				remotes.Notify:FireClient(player, `🐱 월급냥이 귀찮아해요… {math.ceil(d.petCooldown - now)}초 뒤에 다시`)
				return false
			end
			d.petCooldown = now + SalaryConfig.CAT_PET_COOLDOWN
			d.suspicion = math.max(0, d.suspicion - SalaryConfig.CAT_PET_RELIEF)
			d.profile.catPets += 1
			remotes.Notify:FireClient(player, `😺 골골골… 힐링! 의심도 -{SalaryConfig.CAT_PET_RELIEF} (쓰다듬은 횟수 {d.profile.catPets})`)
			if d.profile.catPets >= 10 then
				unlockAchievement(player, d, "cat_lover")
				publishCollection(player, d)
			end
			publish(player, d)
			return true
		end,
		-- 사람이 앉아 일하는 책상들 (월급냥이 키보드 위에 앉을 곳)
		occupiedDesks = function()
			local list = {}
			for player, d in data do
				if not d.fired then
					table.insert(list, { desk = d.desk, player = player })
				end
			end
			return list
		end,
	}

	---------------------------------------------------------------- 🏢 옥상 / 🚪 엘리베이터 (Rooftop 모듈이 불러요)
	---------------------------------------------------------------- 🌱 옥상 텃밭 (RoofGarden 모듈이 불러요)
	local function ensureGarden(profile)
		for i = 1, SalaryConfig.GARDEN_SLOTS do
			if typeof(profile.garden[i]) ~= "table" then
				profile.garden[i] = { seed = "", growth = 0, watered = -1, missed = 0 }
			end
		end
	end
	-- action: "plant"(씨앗 ID, 🎒에서 하나 꺼내요) / "water" / "sell" / "gift" / "clear"
	function Employees.gardenAction(player: Player, action: string, slotIndex: number, arg: any): (boolean, string)
		local d = data[player]
		if not d then
			return false, "잠시 후 다시 해 주세요."
		end
		local profile = d.profile
		ensureGarden(profile)
		local slot = profile.garden[slotIndex]
		if not slot then
			return false, "그 화분은 없어요."
		end
		local today = profile.stats.days
		local now = os.time()
		local seed = SalaryConfig.getSeed(slot.seed)
		local state = SalaryConfig.gardenState(slot, now)
		local message = ""
		if action == "plant" then
			if slot.seed ~= "" then
				return false, "이미 뭔가 자라고 있어요."
			end
			local newSeed = SalaryConfig.getSeed(if typeof(arg) == "string" then arg else "")
			if not newSeed then
				return false, "씨앗을 골라 주세요."
			end
			local have = profile.seeds[newSeed.id] or 0
			if have <= 0 then
				return false, `🌱 {newSeed.emoji} 씨앗이 없어요`
			end
			profile.seeds[newSeed.id] = if have > 1 then have - 1 else nil
			publishSeeds(player, d)
			profile.garden[slotIndex] = { seed = newSeed.id, growth = 0, watered = -1, missed = 0 }
			message = if newSeed.minutes then `🌱 {newSeed.emoji} 심기 완료! 💧 물 주면 {SalaryConfig.gameDurationText(newSeed.minutes)}`
				elseif newSeed.noWater then `🌱 {newSeed.emoji} 심기 완료! 🌵 {newSeed.days}일`
				else `🌱 {newSeed.emoji} 심기 완료! 💧 {newSeed.days}일`
		elseif action == "water" then
			if not seed or state == "dead" then
				return false, "물 줄 식물이 없어요."
			end
			if state == "ripe" then
				return false, "다 자랐어요! 🧺 수확하세요."
			end
			if seed.noWater then
				return false, "🌵 물 안 줘도 돼요"
			end
			if slot.watered == today then
				return false, "💧 오늘은 이미 줬어요"
			end
			slot.watered = today
			if seed.minutes then
				slot.readyAt = now + math.ceil(SalaryConfig.gameMinutesToSeconds(seed.minutes)) -- ⚡ 쾌속: 퇴근 안 기다려요
				message = `💧 물 줌! {SalaryConfig.gameDurationText(seed.minutes)} 뒤 수확`
			else
				message = `💧 물 줌!`
			end
		elseif action == "sell" or action == "gift" then
			if not seed or state ~= "ripe" then
				return false, "아직 수확할 수 없어요."
			end
			if action == "gift" then
				if d.heldGift then
					return false, "🎁 선물은 한 번에 하나만!"
				end
				d.heldGift = `veggie_{seed.id}`
				message = `🎁 {seed.emoji} 챙김! 부장님께 [E] → 의심도 속도 {seed.giftDelta or SalaryConfig.GARDEN_GIFT_DELTA}`
			else
				-- (텃밭 수익은 경력·실적 목표에는 안 들어가요)
				local price = seed.sell
				local extra = ""
				if seed.luck and math.random() < seed.luck.chance then
					price = seed.luck.prize
					extra = " 🍀✨ 행운 대박!!"
					unlockAchievement(player, d, "garden_clover")
				elseif seed.sunsetBonus and ReplicatedStorage:GetAttribute("Sunset") == true then
					price = math.floor(seed.sell * seed.sunsetBonus)
					extra = ` 🌅 노을 보너스 x{seed.sunsetBonus}!`
				end
				profile.money += price
				message = `💰 {seed.emoji} +{price}원{extra}`
			end
			profile.harvests += 1
			unlockAchievement(player, d, "garden_first")
			if seed.id == "strawberry" then
				unlockAchievement(player, d, "garden_strawberry")
			elseif seed.id == "pumpkin" then
				unlockAchievement(player, d, "garden_pumpkin")
			end
			if profile.harvests >= 30 then
				unlockAchievement(player, d, "garden_master")
			end
			if seed.regrow then
				-- 🔁 나무는 안 뽑혀요: regrow일 뒤 또 열려요
				profile.garden[slotIndex] = { seed = seed.id, growth = math.max(0, seed.days - seed.regrow), watered = -1, missed = 0 }
				message ..= ` 🔁 {seed.regrow}일 뒤 또 열려요`
			else
				profile.garden[slotIndex] = { seed = "", growth = 0, watered = -1, missed = 0 }
			end
		elseif action == "clear" then
			if slot.seed == "" then
				return false, "빈 화분이에요."
			end
			profile.garden[slotIndex] = { seed = "", growth = 0, watered = -1, missed = 0 }
			message = "🧹 화분을 비웠어요."
		else
			return false, "잘못된 요청이에요."
		end
		publishCollection(player, d)
		publish(player, d)
		task.spawn(save, player, d)
		return true, message
	end

	-- 퇴근할 때 자라요: 오늘 물을 줬으면 +1일, 안 줬으면 시들고(1) → 이틀 연속이면 말라 죽어요(2)
	--   🌵 noWater: 물 없이도 +1일 / 💦 thirsty: 하루만 걸러도 💀 (SalaryConfig.gardenState)
	-- → 오늘 다 익은 화분 수 (🔔 알림용)
	local function growGarden(d: EmployeeData): number
		local profile = d.profile
		ensureGarden(profile)
		local today = profile.stats.days
		local ripened = 0
		for _, slot in profile.garden do
			local seed = SalaryConfig.getSeed(slot.seed)
			if seed and slot.growth < seed.days then
				local state = SalaryConfig.gardenState(slot, os.time())
				if state == "dead" or state == "ripe" then
					continue -- (⚡ 쾌속 식물이 이미 익었으면 그대로)
				end
				if seed.noWater or slot.watered == today then
					slot.growth += 1
					slot.missed = 0
					if slot.growth >= seed.days then
						ripened += 1
					end
				else
					slot.missed += 1
				end
			end
		end
		return ripened
	end

	---------------------------------------------------------------- 🌷 내 공원 화단 (ParkGarden 모듈이 불러요)
	local function emptyBed()
		return { flower = "", growth = 0, watered = -1, fedStage = -1 }
	end
	local function ensurePark(profile)
		for i = 1, SalaryConfig.PARK_BEDS do
			if typeof(profile.parkBeds[i]) ~= "table" then
				profile.parkBeds[i] = emptyBed()
			end
		end
	end
	-- action: "plant"(꽃 ID, 🎒에서 하나 꺼내요) / "water" / "feed"(🧪 1개) / "clear"
	function Employees.parkAction(player: Player, action: string, index: number, arg: any): (boolean, string)
		local d = data[player]
		if not d then
			return false, "잠시 후 다시 해 주세요."
		end
		local profile = d.profile
		ensurePark(profile)
		local bed = profile.parkBeds[index]
		if not bed then
			return false, "그 화단은 없어요."
		end
		local today = profile.stats.days
		local flower = SalaryConfig.getFlower(bed.flower)
		local state = SalaryConfig.parkBedState(bed)
		local message = ""
		if action == "plant" then
			if state ~= "empty" then
				return false, "이미 꽃이 있어요. 🧹 뽑고 심어요."
			end
			local newFlower = SalaryConfig.getFlower(if typeof(arg) == "string" then arg else "")
			if not newFlower then
				return false, "꽃씨를 골라 주세요."
			end
			local have = profile.flowerSeeds[newFlower.id] or 0
			if have <= 0 then
				return false, `🌷 {newFlower.emoji} 꽃씨가 없어요`
			end
			profile.flowerSeeds[newFlower.id] = if have > 1 then have - 1 else nil
			publishFlowers(player, d)
			profile.parkBeds[index] = { flower = newFlower.id, growth = 0, watered = -1, fedStage = -1 }
			message = `🌷 {newFlower.emoji} 심기 완료! 💧{newFlower.days}일` .. (if newFlower.feeds > 0 then ` · 🧪{newFlower.feeds}번` else "")
		elseif action == "water" then
			if not flower then
				return false, "빈 화단이에요. 꽃씨부터 심어요!"
			end
			if state == "bloomed" then
				return false, `{flower.emoji} 이미 활짝! 물 안 줘도 돼요`
			end
			if bed.watered == today then
				return false, "💧 오늘은 이미 줬어요"
			end
			bed.watered = today
			local needFeed = SalaryConfig.parkNeedsFeed(flower, bed.growth) and bed.fedStage ~= bed.growth
			message = `💧 물 줌!` .. (if needFeed then " 🧪 거름도!" else "")
		elseif action == "feed" then
			if not flower then
				return false, "빈 화단이에요. 꽃씨부터 심어요!"
			end
			if state == "bloomed" then
				return false, `{flower.emoji} 이미 활짝!`
			end
			if not SalaryConfig.parkNeedsFeed(flower, bed.growth) then
				return false, if flower.feeds > 0 then "🧪 아직이에요 (꽃봉오리 때)" else `🧪 {flower.name}은(는) 거름이 필요 없어요!`
			end
			if bed.fedStage == bed.growth then
				return false, "🧪 이미 줬어요"
			end
			if profile.fertilizer <= 0 then
				return false, "🧪 거름이 없어요"
			end
			profile.fertilizer -= 1
			publishFlowers(player, d)
			bed.fedStage = bed.growth
			message = `🧪 거름 줌!` .. (if bed.watered == today then "" else " 💧 물도!")
		elseif action == "clear" then
			if state == "empty" then
				return false, "빈 화단이에요."
			end
			profile.parkBeds[index] = emptyBed()
			message = "🧹 화단을 비웠어요"
		else
			return false, "잘못된 요청이에요."
		end
		publishCollection(player, d)
		task.spawn(save, player, d)
		return true, message
	end

	-- 퇴근할 때 자라요: 오늘 💧 물을 줬고 (거름이 필요한 단계면 🧪도) → +1단계. 안 줬으면 그냥 멈춰요 (안 죽어요)
	--   다 자라면 활짝 (영원히 안 시들어요) → 🏆 업적 확인
	local function growPark(player: Player, d: EmployeeData)
		local profile = d.profile
		ensurePark(profile)
		local today = profile.stats.days
		local bloomedNow = 0
		for _, bed in profile.parkBeds do
			local flower = SalaryConfig.getFlower(bed.flower)
			if flower and bed.growth < flower.days and bed.watered == today then
				if not SalaryConfig.parkNeedsFeed(flower, bed.growth) or bed.fedStage == bed.growth then
					bed.growth += 1
					if bed.growth >= flower.days then
						bloomedNow += 1
					end
				end
			end
		end
		if bloomedNow > 0 then
			pushNotice(player, "🌷", `공원 화단에 꽃이 활짝 폈어요! ({bloomedNow}곳)`, "park")
		end
		local _, bloomed, kinds = SalaryConfig.parkBonus(profile.parkBeds)
		if bloomed >= SalaryConfig.PARK_BEDS then
			unlockAchievement(player, d, "park_gardener")
			if kinds >= SalaryConfig.PARK_BEDS then
				unlockAchievement(player, d, "park_rainbow")
			end
		end
	end

	Employees.roofHooks = {
		useGuardGift = function(player: Player, giftId: string): boolean
			return Employees.useGuardGift(player, giftId)
		end,
		-- 🏀 옥상 농구 상금 (하루 HOOP_DAILY_PRIZES번까지) → (준 돈, 남은 횟수)
		-- 🧺 점심 옥상 피크닉 (하루 한 번): 오후 의심도 속도 ↓, 함께 먹으면 보너스
		picnic = function(player: Player, together: boolean)
			local d = data[player]
			if not d or d.fired or daily(d).picnic then
				return
			end
			daily(d).picnic = true
			player:SetAttribute("PicnicDone", true) -- (상태 창 "🧺 피크닉 ✅")
			local ate = false
			for _, foodId in SalaryConfig.PICNIC_FOODS do
				if d.buffs[foodId] then
					ate = true
				end
			end
			local delta = if ate then SalaryConfig.PICNIC_FOOD_SPEED else SalaryConfig.PICNIC_SPEED
			adjustSpeed(player, d, "review", false, delta, if ate then "🍱 옥상 도시락 피크닉" else "🧺 옥상 피크닉")
			local lines = { if ate then `🍱 푸드트럭 도시락으로 옥상 피크닉! 오후 의심도 속도 {delta}` else `🧺 옥상 피크닉! 오후 의심도 속도 {delta} (푸드트럭 음식을 먹으면 두 배)` }
			if together then
				d.today.eventBonus += SalaryConfig.PICNIC_TOGETHER
				remotes.Bonus:FireClient(player, "🧺 함께 먹으니 더 맛있다!", SalaryConfig.PICNIC_TOGETHER)
				table.insert(lines, `👥 함께 먹기 보너스 +{SalaryConfig.PICNIC_TOGETHER}원`)
			end
			table.insert(lines, "⏰ 점심 끝나기 전에 자리로!")
			remotes.Notify:FireClient(player, table.concat(lines, "\n"))
			publish(player, d)
		end,
		-- 🏆 옥상 기록판에서 남의 1위를 빼앗았어요: 그날 보너스 (명세서 "돌발 이벤트 보너스"에 합쳐요)
		roofRecordBonus = function(player: Player, label: string): number
			local d = data[player]
			if not d then
				return 0
			end
			local amount = SalaryConfig.ROOF_RECORD_BONUS
			d.today.eventBonus += amount
			remotes.Bonus:FireClient(player, label, amount)
			publish(player, d)
			return amount
		end,
		hoopPrize = function(player: Player, amount: number): (number, number)
			local d = data[player]
			if not d then
				return 0, 0
			end
			local used = daily(d).hoopPrizes or 0
			if used >= SalaryConfig.HOOP_DAILY_PRIZES then
				return 0, 0
			end
			daily(d).hoopPrizes = used + 1
			d.profile.money += amount
			publish(player, d)
			task.spawn(save, player, d)
			return amount, SalaryConfig.HOOP_DAILY_PRIZES - daily(d).hoopPrizes
		end,
		-- 🌅 노을을 충분히 감상했어요 (하루 한 번) → 의심도 0 + 오늘의 의심도 속도 ↓
		sunsetWatched = function(player: Player): boolean
			local d = data[player]
			if not d or d.fired or daily(d).sunset then
				return false
			end
			daily(d).sunset = true
			d.suspicion = 0
			adjustSpeed(player, d, "sunset", false, SalaryConfig.SUNSET_DELTA, "🌅 노을 보며 힐링")
			unlockAchievement(player, d, "sunset_watch")
			publishCollection(player, d)
			publish(player, d)
			return true
		end,
		-- 📸 노을 사진 → (오늘 첫 장인가, 앨범 장수, 상금)
		sunsetPhoto = function(player: Player): (boolean, number, number)
			local d = data[player]
			if not d then
				return false, 0, 0
			end
			unlockAchievement(player, d, "sunset_photo")
			if daily(d).sunsetPhoto then
				publishCollection(player, d)
				return false, d.profile.sunsetPhotos, 0
			end
			daily(d).sunsetPhoto = true
			d.profile.sunsetPhotos += 1
			d.profile.money += SalaryConfig.SUNSET_PHOTO_PRIZE
			if d.profile.sunsetPhotos >= 5 then
				unlockAchievement(player, d, "sunset_album")
			end
			publishCollection(player, d)
			publish(player, d)
			task.spawn(save, player, d)
			return true, d.profile.sunsetPhotos, SalaryConfig.SUNSET_PHOTO_PRIZE
		end,
		-- 🔭 관찰 일지에 장면 기록 → (처음인가, 보상)
		sceneFound = function(player: Player, sceneId: string): (boolean, number)
			local d = data[player]
			local scene = SalaryConfig.getScopeScene(sceneId)
			if not d or not scene or d.profile.scenes[sceneId] then
				return false, 0
			end
			d.profile.scenes[sceneId] = true
			local reward = SalaryConfig.ScopeRewards[scene.rarity] or 0
			d.profile.money += reward
			local count = 0
			for _ in d.profile.scenes do
				count += 1
			end
			unlockAchievement(player, d, "scope_first")
			if count >= 10 then
				unlockAchievement(player, d, "scope_ten")
			end
			if count >= #SalaryConfig.ScopeScenes then
				unlockAchievement(player, d, "scope_all")
			end
			publishCollection(player, d)
			publish(player, d)
			task.spawn(save, player, d)
			return true, reward
		end,
		gardenAction = function(player: Player, action: string, slotIndex: number, arg: any): (boolean, string)
			return Employees.gardenAction(player, action, slotIndex, arg)
		end,
		-- ✈️ 종이비행기 상금 (하루 PLANE_DAILY_PRIZES번까지) → (준 돈, 오늘 남은 횟수)
		planePrize = function(player: Player, amount: number): (number, number)
			local d = data[player]
			if not d then
				return 0, 0
			end
			local used = daily(d).planePrizes or 0
			if used >= SalaryConfig.PLANE_DAILY_PRIZES then
				return 0, 0
			end
			daily(d).planePrizes = used + 1
			d.profile.money += amount
			publish(player, d)
			task.spawn(save, player, d)
			return amount, SalaryConfig.PLANE_DAILY_PRIZES - daily(d).planePrizes
		end,
		-- ✈️ 되돌아온 종이비행기가 👮 옥상 경비원 머리에 꽂혔어요! (경비원이 부장님께 일러요)
		planeBossHit = function(player: Player)
			local d = data[player]
			if not d or d.fired then
				return
			end
			unlockAchievement(player, d, "plane_boss")
			publishCollection(player, d)
			d.suspicion = math.min(99, d.suspicion + SalaryConfig.PLANE_BOSS_HIT_SUSPICION)
			remotes.Notify:FireClient(player, `🤕 경비원: "이거 누구 보고서예요?! 부장님께 말씀드려야겠네~" 의심도 +{SalaryConfig.PLANE_BOSS_HIT_SUSPICION}`)
			publish(player, d)
		end,
		-- ✈️ 내 최고 기록 → (새 기록인가, 최고 기록)
		planeBest = function(player: Player, distance: number): (boolean, number)
			local d = data[player]
			if not d then
				return false, 0
			end
			local rounded = math.floor(distance)
			if rounded > d.profile.planeBest then
				d.profile.planeBest = rounded
				task.spawn(save, player, d)
				return true, rounded
			end
			return false, d.profile.planeBest
		end,
		-- 💸 옥상 결제 (지금은 안 써요: 🐦 비둘기는 🎒 과자로 바뀌었어요)
		charge = function(player: Player, price: number): (boolean, string)
			return Employees.chargeClaw(player, price)
		end,
		-- 🍪 🎒에 이 과자가 있나 (개수)
		pigeonSnackCount = function(player: Player, snackId: string): number
			local d = data[player]
			return if d then d.profile.pigeonSnacks[snackId] or 0 else 0
		end,
		-- 🐦 비둘기 과자는 하루 한 번만 (내 근무일 기준, 다시 들어와도 그대로)
		pigeonFedToday = function(player: Player): boolean
			local d = data[player]
			return d ~= nil and daily(d).pigeonFed == true
		end,
		-- 🍪 🎒에서 과자 하나 꺼내요 (없으면 false) · 오늘 줬다고 표시해요
		useSnack = function(player: Player, snackId: string): boolean
			local d = data[player]
			local count = d and d.profile.pigeonSnacks[snackId] or 0
			if not d or count <= 0 or daily(d).pigeonFed == true then
				return false
			end
			daily(d).pigeonFed = true
			d.profile.pigeonSnacks[snackId] = if count > 1 then count - 1 else nil
			publishPigeonSnacks(player, d)
			return true
		end,
		-- 🎁 비둘기의 보은: 과자를 줬을 때 선물을 물어 올까? → 선물 ID (안 오면 nil)
		--   하루 PIGEON_GIFT_DAILY번까지 (📅 내 근무일 기준이라 다시 들어와도 그대로)
		pigeonGiftRoll = function(player: Player, levelIndex: number, snackId: string): string?
			local d = data[player]
			if not d then
				return nil
			end
			local today = daily(d)
			local used = today.pigeonGifts or 0
			if used >= SalaryConfig.PIGEON_GIFT_DAILY then
				return nil
			end
			local snack = SalaryConfig.getPigeonSnack(snackId)
			if math.random() >= SalaryConfig.pigeonGiftChance(levelIndex, snack) then
				return nil
			end
			today.pigeonGifts = used + 1
			return SalaryConfig.rollPigeonTreasure(levelIndex, snack).id
		end,
		-- 🎁 선물을 못 받았어요 (옥상에 없었거나 안 주웠어요) → 오늘 횟수 돌려줘요
		pigeonGiftMissed = function(player: Player)
			local d = data[player]
			if not d then
				return
			end
			local today = daily(d)
			today.pigeonGifts = math.max(0, (today.pigeonGifts or 0) - 1)
		end,
		-- 🎁 비둘기가 물어 온 선물을 주웠어요 → 메시지 (돈은 통장으로 바로, 승진 경험치는 아니에요)
		-- 🐦 비둘기가 선물을 떨어뜨렸어요 → 🔔 알림
		pigeonGiftDropped = function(player: Player, _treasureId: string)
			pushNotice(player, "🐦", "비둘기가 선물을 물어 왔어요! 옥상에서 주워요", "pigeon")
		end,
		pigeonGiftPicked = function(player: Player, treasureId: string): string
			local d = data[player]
			local treasure = SalaryConfig.getPigeonTreasure(treasureId)
			if not d or not treasure then
				return ""
			end
			local count = d.profile.pigeonTreasures[treasure.id] or 0
			d.profile.pigeonTreasures[treasure.id] = count + 1
			local message
			if treasure.kind == "money" then
				local amount = math.random(treasure.min, treasure.max)
				d.profile.money += amount
				message = `🎁 비둘기 선물! {treasure.emoji} {treasure.name} +{amount}원`
			elseif treasure.kind == "tickets" then
				local amount = math.random(treasure.min, treasure.max)
				d.profile.tickets += amount
				publishPlushies(player, d) -- (🎟️ 티켓 개수도 같이 보내요)
				message = `🎁 비둘기 선물! {treasure.emoji} {treasure.name} 🎟️ +{amount}장`
			elseif treasure.kind == "valuable" then
				local first = count == 0
				local amount = if first then treasure.value else math.floor(treasure.value * SalaryConfig.PIGEON_TREASURE_RESELL)
				d.profile.money += amount
				message = if first
					then `🎁 {treasure.emoji} {treasure.name} 발견! 사례금 +{amount}원`
					else `🎁 또 {treasure.emoji} {treasure.name}?! 중고로 팔아서 +{amount}원`
			else
				message = `🎁 비둘기 선물…? {treasure.emoji} {treasure.name} 😂`
			end
			unlockAchievement(player, d, "pigeon_gift")
			if treasure.id == "gem" then
				unlockAchievement(player, d, "pigeon_gem")
			end
			local allJokes = true
			for _, other in SalaryConfig.PigeonTreasures do
				if other.kind == "joke" and (d.profile.pigeonTreasures[other.id] or 0) == 0 then
					allJokes = false
				end
			end
			if allJokes then
				unlockAchievement(player, d, "pigeon_socks")
			end
			publishCollection(player, d)
			publish(player, d)
			task.spawn(save, player, d)
			return message
		end,
		-- 🐦 과자를 줬어요 → 친밀도 +점수 (과자마다 1~3점)
		pigeonFed = function(player: Player, amount: number?): number
			local d = data[player]
			if not d then
				return 0
			end
			d.profile.pigeonFeeds += math.max(1, math.floor(amount or 1))
			d.pigeonFedToday = true
			unlockAchievement(player, d, "pigeon_friend")
			publishCollection(player, d)
			publish(player, d)
			task.spawn(save, player, d)
			return d.profile.pigeonFeeds
		end,
		-- 🐦 비둘기를 만났어요 → 관찰 노트 (처음이면 true)
		pigeonSeen = function(player: Player, pigeonId: string): boolean
			local d = data[player]
			if not d then
				return false
			end
			local first = (d.profile.pigeons[pigeonId] or 0) == 0
			d.profile.pigeons[pigeonId] = (d.profile.pigeons[pigeonId] or 0) + 1
			if pigeonId == "white" then
				unlockAchievement(player, d, "pigeon_white")
			elseif pigeonId == "crown" or pigeonId == "rainbow" then
				unlockAchievement(player, d, "pigeon_legend")
			end
			local all = true
			for _, kind in SalaryConfig.Pigeons do
				if (d.profile.pigeons[kind.id] or 0) == 0 then
					all = false
				end
			end
			if all then
				unlockAchievement(player, d, "pigeon_all")
			end
			publishCollection(player, d)
			publish(player, d)
			return first
		end,
		-- 🚪 엘리베이터 미니게임 실패 → 의심도 + (100이 되면 적발)
		stare = function(player: Player, line: string)
			local d = data[player]
			if not d or d.fired then
				return
			end
			if daily(d).halfday then
				return -- 🏖️ 반차 중
			end
			d.suspicion += SalaryConfig.ELEVATOR_FAIL
			adjustSpeed(player, d, "elevatorFail")
			publish(player, d)
			if d.suspicion >= 100 then
				caught(player, d, line, true)
			end
		end,
		ninja = function(player: Player): number
			local d = data[player]
			if not d then
				return 0
			end
			d.profile.elevatorNinja += 1
			adjustSpeed(player, d, "elevatorNinja")
			task.spawn(save, player, d)
			return d.profile.elevatorNinja
		end,
		unlock = function(player: Player, achievementId: string)
			local d = data[player]
			if d then
				unlockAchievement(player, d, achievementId)
				publishCollection(player, d)
			end
		end,
	}

	---------------------------------------------------------------- 🪑 내 자리 꾸미기 (Decor 모듈이 불러요)
	Employees.decorApi = {
		hooks = Employees.hooks,
		-- 🚚 쇼핑몰 주문 (돈은 지금, 물건은 다음 근무일 📦 택배 보관함으로)
		placeOrder = function(player: Player, d: EmployeeData, kind: string, itemId: string, price: number, label: string): (boolean, string)
			return placeOrder(player, d, kind, itemId, price, label)
		end,
		ordered = function(d: EmployeeData, kind: string, itemId: string): boolean
			return orderCount(d, kind, itemId) > 0
		end,
		grantDecor = nil :: ((Player, EmployeeData, string) -> string?)?, -- 📦 택배 뜯을 때 (Decor 모듈이 채워요)
		get = function(player: Player): EmployeeData?
			return data[player]
		end,
		list = function()
			return data
		end,
		charge = function(player: Player, price: number): (boolean, string)
			return Employees.chargeClaw(player, price)
		end,
		unlock = function(player: Player, d: EmployeeData, achievementId: string)
			unlockAchievement(player, d, achievementId)
			publishCollection(player, d)
		end,
		save = function(player: Player, d: EmployeeData)
			task.spawn(save, player, d)
		end,
	}

	---------------------------------------------------------------- 📦 택배 보관함 → 들고 가서 내 자리에서 뜯기 (Delivery 모듈이 불러요)
	Employees.deliveryApi = {
		hooks = Employees.hooks,
		get = function(player: Player): EmployeeData?
			return data[player]
		end,
		list = function()
			return data
		end,
		isSeated = function(player: Player): boolean
			local d = data[player]
			return d ~= nil and isSeated(player, d)
		end,
		-- 📦 택배 뜯기: 도착한 주문을 지우고 물건을 줘요 → 화면에 보여 줄 이름 (없는 주문이면 nil)
		unbox = function(player: Player, d: EmployeeData, orderId: number): string?
			local index = nil
			for i, order in d.profile.orders do
				if order.id == orderId and order.arrived == true then
					index = i
				end
			end
			if not index then
				return nil
			end
			local order = table.remove(d.profile.orders, index)
			local label = nil
			if order.kind == "decor" and Employees.decorApi.grantDecor then
				label = Employees.decorApi.grantDecor(player, d, order.itemId)
			elseif order.kind == "upgrade" then
				label = grantUpgrade(player, d, order.itemId)
			end
			publishOrders(player, d)
			task.spawn(save, player, d)
			return label or "📦 물건"
		end,
		notify = function(player: Player, text: string)
			remotes.Notify:FireClient(player, text)
		end,
	}

	---------------------------------------------------------------- 📋 긴급 프로젝트 / 🎁 선물 (Missions 모듈이 불러요)
	Employees.missionApi = {
		get = function(player: Player): EmployeeData?
			return data[player]
		end,
		isSeated = function(player: Player): boolean
			local d = data[player]
			return d ~= nil and isSeated(player, d)
		end,
		-- 성공 보상: 경고가 있으면 -1, 없으면 보너스
		-- 📚 자격증 특전: 🏯 한국사 = 퀴즈 오답 한 번 더 / 📊 엑셀 = 제한 시간 +20초
		quizBonus = function(player: Player): number
			local d = data[player]
			return if d and hasCert(d, "history") then 1 else 0
		end,
		-- 🤝 이 동료와 친밀도 ❤️ 개수 (결재 도장 단짝 보너스)
		friendLevel = function(player: Player, name: string): number
			local d = data[player]
			return if d then SalaryConfig.friendLevel(friendPoints(d, name)) else 0
		end,
		timeBonus = function(player: Player): number
			local d = data[player]
			return if d and hasCert(d, "excel") then 20 else 0
		end,
		-- 📋 프로젝트 실패 → 부장님 눈이 더 날카로워져요
		failed = function(player: Player)
			local d = data[player]
			if d and not d.fired then
				adjustSpeed(player, d, "missionFail")
			end
		end,
		reward = function(player: Player, missionId: string): string
			local d = data[player]
			if not d then
				return ""
			end
			local profile = d.profile
			local text
			if profile.warnings > 0 then
				profile.warnings -= 1
				text = `경고 -1! (남은 경고 {profile.warnings}/{SalaryConfig.MAX_WARNINGS})`
			else
				d.today.eventBonus += SalaryConfig.MISSION_BONUS
				text = `보너스 +{SalaryConfig.MISSION_BONUS}원 (퇴근 때 지급)`
			end
			profile.missionsDone[missionId] = true
			adjustSpeed(player, d, "missionSuccess")
			unlockAchievement(player, d, "mission_clear")
			local all = true
			for id, mission in SalaryConfig.Missions do
				if not mission.company and not profile.missionsDone[id] then
					all = false -- (회사 전용 미션은 빼고 세요)
				end
			end
			if all then
				unlockAchievement(player, d, "mission_master")
			end
			publishCollection(player, d)
			publish(player, d)
			task.spawn(save, player, d)
			return text
		end,
		-- 👔 부장님께 드릴 수 있는 것 목록 ({ id, name }): 들고 있는 선물 · 포장 커피 · 수면제 커피
		giveOptions = function(player: Player): { { id: string, name: string } }
			local d = data[player]
			local options = {}
			if not d then
				return options
			end
			if d.heldGift then
				local gift = SalaryConfig.getStreetItem("store", d.heldGift)
				table.insert(options, { id = "gift", name = if gift then `{gift.emoji} {gift.name}` else "🥬 직접 기른 채소" })
			end
			local bag = d.profile.bag or {}
			if (bag.coffee or 0) > 0 then
				table.insert(options, { id = "coffee", name = "🥤 포장 커피" })
			end
			if (bag.sleepCoffee or 0) > 0 then
				table.insert(options, { id = "sleepCoffee", name = "😴 수면제 커피" })
			end
			return options
		end,
		-- 🥤 포장 커피 / 😴 수면제 커피 드리기 → (드렸는지, 부장님 대사, 안내 문구)
		giveBag = function(player: Player, itemId: string): (boolean, string, string)
			local d = data[player]
			local bag = d and d.profile.bag
			if not d or not bag or (bag[itemId] or 0) <= 0 then
				return false, "", ""
			end
			local function take()
				bag[itemId] = if bag[itemId] > 1 then bag[itemId] - 1 else nil
				publishBag(player, d)
				task.spawn(save, player, d)
			end
			if itemId == "coffee" then
				if daily(d).bossCoffee then
					return false, "커피는 아까 마셨네~ 고맙지만 내일 주게.", "🥤 커피는 하루에 한 번만 통해요."
				end
				daily(d).bossCoffee = true
				take()
				adjustSpeed(player, d, "bossCoffee", false, SalaryConfig.BOSS_COFFEE_DELTA, "🥤 부장님께 커피")
				publish(player, d)
				return true, "오, 커피? 센스 있구만~ ☕", `🥤 오늘의 의심도 속도 {SalaryConfig.BOSS_COFFEE_DELTA}`
			elseif itemId == "sleepCoffee" then
				if dayCycle.phase ~= "work" or not boss.active or events:is("drill") or events:is("workshop") then
					return false, "", "😴 지금은 드릴 수 없어요. (근무 중인 부장님께만)"
				end
				if sleepDay == dayCycle.day then
					return false, "커피? 아까 마시고 속이 좀 안 좋아서… 됐네.", "😴 수면제 커피는 하루에 한 번만 통해요. (서버 전체)"
				end
				take()
				-- 가끔은 맛이 이상하다고 눈치채요
				if math.random() < SalaryConfig.SLEEP_FAIL_CHANCE then
					d.suspicion = math.min(99, d.suspicion + SalaryConfig.SLEEP_FAIL_SUSPICION)
					publish(player, d)
					return true, "…이 커피, 맛이 왜 이래? 자네 뭘 탄 건가?! 🤨", `😱 들켰어요! 의심도 +{SalaryConfig.SLEEP_FAIL_SUSPICION} (수면제 커피는 사라졌어요)`
				end
				sleepDay = dayCycle.day
				sleepToken += 1
				local myToken = sleepToken
				boss:sleep()
				local bossToken = boss.token -- (그사이 점심·훈련·워크숍이 시작되면 부장님 일정이 바뀌어요)
				local seconds = SalaryConfig.gameMinutesToSeconds(SalaryConfig.SLEEP_MINUTES)
				for other in data do
					remotes.Notify:FireClient(other, `😴 {player.DisplayName} 님이 드린 커피를 마신 부장님이 꾸벅꾸벅… 2시간 동안 자요! 지금이 기회~`, 4)
				end
				task.delay(seconds, function()
					if sleepToken == myToken and boss.token == bossToken and dayCycle.phase == "work" and not boss.active then
						boss:wake()
						for other in data do
							remotes.Notify:FireClient(other, "😠 부장님이 깼어요! 일하는 척!")
						end
						local giver = data[player]
						if giver and player.Parent then
							adjustSpeed(player, giver, "sleepWake", false, SalaryConfig.SLEEP_WAKE_DELTA, "😠 커피 준 사람을 수상하게 보는 부장님")
						end
					end
				end)
				return true, "", `😴 성공! 부장님이 {math.floor(seconds)}초 동안 자요. (깨면 오늘의 의심도 속도 +{SalaryConfig.SLEEP_WAKE_DELTA})`
			end
			return false, "", ""
		end,
		-- 🎁 들고 있는 선물을 부장님께 드리기 → (드렸는지, 부장님 대사, 안내 문구)
		giveGift = function(player: Player): (boolean, string, string)
			local d = data[player]
			if not d or not d.heldGift then
				return false, "", ""
			end
			local giftId = d.heldGift :: string
			local profile = d.profile
			if giftId == "hongsam" then
				-- 🎁 하루에 한 번만 (예전엔 '5일에 한 번'이었는데, 서버가 바뀌면 날짜가 꼬여서 하루 단위로 바꿨어요)
				if daily(d).hongsam then
					return false, "허허, 오늘 벌써 받았잖아~ 내일 줘.", "🎁 홍삼은 하루에 한 번만 통해요."
				end
				daily(d).hongsam = true
				profile.lastHongsamDay = dayCycle.day
				d.heldGift = nil
				local text
				if profile.warnings > 0 then
					profile.warnings -= 1
					unlockAchievement(player, d, "gift_hongsam")
					publishCollection(player, d)
					text = `🎁 경고 -1! (남은 경고 {profile.warnings}/{SalaryConfig.MAX_WARNINGS})`
				else
					reserveSpeed(d, "hongsam")
					text = `🎁 경고가 없어서 대신 내일 의심도 속도 {SalaryConfig.SpeedFactors.hongsam.delta}`
				end
				publish(player, d)
				task.spawn(save, player, d)
				return true, "어허, 뭘 이런 걸 다~ 😊 (홍삼 최고지)", text
			elseif giftId == "flowers" then
				d.heldGift = nil
				adjustSpeed(player, d, "flowers")
				publish(player, d)
				return true, "오~ 꽃이네? 사무실이 환해졌어 💐", `💐 오늘 의심도 속도 {SalaryConfig.SpeedFactors.flowers.delta}`
			elseif string.match(giftId, "^veggie_") then
				-- 🥬 직접 기른 채소 → 오늘의 의심도 속도 ↓
				local seed = SalaryConfig.getSeed(string.match(giftId, "^veggie_(.+)$") or "")
				d.heldGift = nil
				local giftDelta = if seed and seed.giftDelta then seed.giftDelta else SalaryConfig.GARDEN_GIFT_DELTA -- (🌹 장미는 2배)
				adjustSpeed(player, d, "veggie", false, giftDelta, `{if seed then seed.emoji else "🥬"} 직접 기른 채소 선물`)
				unlockAchievement(player, d, "garden_gift")
				publishCollection(player, d)
				publish(player, d)
				local name = if seed then seed.name else "채소"
				if seed and seed.giftDelta then
					return true, `어머, {name}?! 직접 길렀다고? 자네 낭만 있구만~ 💘`, `{seed.emoji} 오늘의 의심도 속도 {giftDelta}`
				end
				return true, `오~ {name}? 직접 길렀다고? 건강하네! 🌱`, `🥬 오늘의 의심도 속도 {giftDelta}`
			elseif giftId == "choco" then
				d.heldGift = nil
				d.suspicion = math.max(0, d.suspicion - SalaryConfig.CHOCO_SUSPICION)
				adjustSpeed(player, d, "choco")
				publish(player, d)
				return true, "초콜릿? 당 떨어졌는데 잘됐네 🍫", `🍫 의심도 -{SalaryConfig.CHOCO_SUSPICION}`
			end
			return false, "", ""
		end,
	}

	---------------------------------------------------------------- 🍻 회식 (Dinner 모듈이 불러요)
	function Employees.dinnerParticipants(): { Player }
		local list = {}
		for player, d in data do
			if not d.fired then
				table.insert(list, player)
			end
		end
		return list
	end
	function Employees.dinnerReward(player: Player, score: number)
		local d = data[player]
		if not d then
			return
		end
		local mood = if score >= 6 then 0.75 elseif score >= 3 then 0.9 elseif score <= -2 then 1.15 else 1
		d.bossMood = mood
		d.bossMoodDay = dayCycle.day + 1
		if mood ~= 1 then
			reserveSpeed(d, "dinner", mood - 1) -- 🍻 내일 아침 의심도 속도에 반영 (0.75 → -0.25)
		end
		local bonus = math.max(0, score) * SalaryConfig.DINNER_POINT
		if bonus > 0 then
			d.profile.money += bonus
			d.profile.xp += bonus
			remotes.Bonus:FireClient(player, `🍻 회식 점수 {score}점!`, bonus)
		end
		if score >= 6 then
			unlockAchievement(player, d, "dinner_ace")
			publishCollection(player, d)
		end
		remotes.Dinner:FireClient(player, "end", score, mood)
		publish(player, d)
		task.spawn(save, player, d)
	end

	---------------------------------------------------------------- 🎲 돌발 이벤트 연결
	events.snacks = snacks
	events.notifyAll = function(message: string, officeOnly: boolean?)
		for player in data do
			if officeOnly and not Employees.inOffice(player) then
				continue -- 사무실 밖(옥상·공원·거리)에 있으면 사무실 소식은 안 보내요
			end
			remotes.Notify:FireClient(player, message)
		end
	end
	-- 🚒 소방 훈련 인원 점검: 집결지에 있으면 보너스, 없으면 경고
	events.onDrillCheck = function(isInZone: (Vector3) -> boolean)
		for player, d in data do
			if d.fired then
				continue
			end
			local character = player.Character
			local root = character and character:FindFirstChild("HumanoidRootPart") :: BasePart?
			if root and isInZone(root.Position) then
				d.today.eventBonus += SalaryConfig.DRILL_BONUS
				remotes.Bonus:FireClient(player, "🚒 모범 대피!", SalaryConfig.DRILL_BONUS)
				adjustSpeed(player, d, "drill")
				unlockAchievement(player, d, "drill_hero")
				publishCollection(player, d)
			elseif daily(d).halfday then
				-- 🏖️ 반차 중이라 훈련 열외
			else
				caught(player, d, "소방 훈련에 안 나왔어요?! 시말서 쓰세요!")
			end
		end
	end

	---------------------------------------------------------------- 📊 인사평가 + 🙊 동료 고자질 (Review 모듈)
	reviewApi = Review.start({
		office = office,
		boss = boss,
		dayCycle = dayCycle,
		remotes = remotes,
		coworkers = coworkers,
		data = data,
		friendPoints = friendPoints,
		addFriendship = addFriendship,
		daily = daily,
		pushNotice = pushNotice,
		charge = function(player: Player, price: number): boolean
			return (Employees.chargeClaw(player, price))
		end,
		-- 🎒 가방에서 하나 꺼내기 (없으면 false)
		takeBag = function(player: Player, d: EmployeeData, itemId: string): boolean
			local bag = d.profile.bag
			if not bag or (bag[itemId] or 0) <= 0 then
				return false
			end
			bag[itemId] = if bag[itemId] > 1 then bag[itemId] - 1 else nil
			publishBag(player, d)
			return true
		end,
		-- 🎁 동료에게 줄 것 꺼내기: 들고 있는 간식 먼저, 없으면 🎒 포장 커피 → 준 물건 이름 (없으면 nil)
		takeGift = function(player: Player, d: EmployeeData): string?
			local held = d.heldSnack
			if held then
				local snack = SalaryConfig.getSnack(held.id)
				d.heldSnack = nil
				if d.deskAction == "snack" then
					d.deskAction = "work" -- (먹으려던 간식을 줬으니 먹기는 취소)
				end
				publish(player, d)
				return if snack then `{snack.emoji} {snack.name}` else "🍪 간식"
			end
			local bag = d.profile.bag
			if bag and (bag.coffee or 0) > 0 then
				bag.coffee = if bag.coffee > 1 then bag.coffee - 1 else nil
				publishBag(player, d)
				return "🥤 포장 커피"
			end
			return nil
		end,
		-- 📄 업무 떠넘기기: 오늘 업무 할당량의 일부를 채워 줘요 → 채운 초
		-- 🔦 순찰: 시작(끝나는 시각 기록 → 자리 부재 멈춤) · 지적 한 명당 실적
		patrolStart = function(d: EmployeeData, untilClock: number)
			(d :: any).patrolUntil = untilClock
		end,
		patrolReward = function(player: Player, d: EmployeeData, amount: number, bonusOnly: boolean?)
			d.today.patrolBonus = (d.today.patrolBonus or 0) + amount
			if not bonusOnly then
				d.today.patrolCatches = (d.today.patrolCatches or 0) + 1
			end
			remotes.Bonus:FireClient(player, if bonusOnly then "🔦 전원 적발 보너스!" else "🔦 순찰 실적!", amount)
			publish(player, d)
		end,
		-- ⏩ 오늘의 의심도 속도 바꾸기 (순찰을 성실히 돌았을 때 등)
		speed = function(player: Player, d: EmployeeData, delta: number, label: string)
			adjustSpeed(player, d, "review", false, delta, label)
		end,
		unlock = function(player: Player, d: EmployeeData, achievementId: string)
			unlockAchievement(player, d, achievementId)
			publishCollection(player, d)
		end,
		delegate = function(player: Player, d: EmployeeData, share: number?): number -- (share: 🐣 후배는 몫이 달라요)
			local seconds = math.floor(quotaOf(d) * (share or SalaryConfig.DELEGATE_SHARE))
			d.workSeconds += seconds
			publish(player, d)
			return seconds
		end,
		hasGift = function(d: EmployeeData): boolean
			return d.heldSnack ~= nil or (d.profile.bag ~= nil and (d.profile.bag.coffee or 0) > 0)
		end,
		chat = function(player: Player, coworker)
			Employees.startChat(player, coworker)
		end,
		isWorking = function(player: Player, d: EmployeeData): boolean
			return isSeated(player, d) and d.state == "work"
		end,
		onHalfDay = function(d: EmployeeData): boolean
			return daily(d).halfday == true
		end,
		eventBusy = function(): boolean
			return Employees.hooks.eventBusy ~= nil and Employees.hooks.eventBusy()
		end,
		-- 🙊 동료가 부장님께 일렀어요 → 의심도가 오르고 부장님이 와요
		tattled = function(player: Player, d: EmployeeData, name: string)
			d.suspicion = math.min(95, d.suspicion + SalaryConfig.REVIEW_TATTLE_SUSPICION)
			adjustSpeed(player, d, "npcTattle", false, SalaryConfig.REVIEW_TATTLE_DELTA, `🙊 {name} 고자질`)
			-- 부장님은 사무실 안에서만 찾아와요 (내가 단지·옥상에 있으면 빈자리를 보러 가요: 건물 밖까지 쫓아 나오지 않게)
			local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart") :: BasePart?
			if root and office.insideOffice(root.Position) then
				boss:callTo(root.Position)
			else
				boss:callTo(d.desk.seat.Position)
			end
			publish(player, d)
		end,
	})

	Employees.reviewApi = reviewApi -- (init이 옥상을 지은 뒤 setRoof로 알려 줘요)
	Employees.coworkerMenu = reviewApi.menu -- 💬 동료 [E] 말 걸기: 고를 게 여러 개면 창을 띄워요

	---------------------------------------------------------------- 하루 일정
	local commuteCount = 0
	dayCycle:on("dayStart", function(weekday)
		boss:startDay(weekday)
		snacks.restock()
		local isMonday = weekday == SalaryConfig.Weekdays[1]
		for player, d in data do
			if d.fired then
				d.fired = false
				d.profile.daily = nil -- (해고된 날은 근무일이 안 늘어서, 하루 한 번 기록을 새로 시작해요)
				remotes.Notify:FireClient(player, `📋 {Ranks[d.profile.rank].name}(으)로 재입사를 환영합니다… 이번엔 잘 좀 해 봐요.`)
			elseif isMonday and dayCycle.day > 1 and d.profile.warnings > 0 then
				d.profile.warnings = 0
				remotes.Notify:FireClient(player, "📅 새로운 한 주! 경고가 초기화됐어요.")
			end
			d.today = newDay()
			d.suspicion, d.workSeconds, d.combo = 0, 0, 1
			d.suspicionDanger = false
			d.deskAction, d.state, d.returnUntil = "work", "work", nil
			d.energyActive = false
			endActivity(d)
			d.ramenToday = 0
			d.heldSnack = nil
			d.leeWatch, d.leeBribed = 0, false
			d.away, d.awayWarned = 0, false
			d.buffs = {} -- 카페 음료 효과는 하루만
			player:SetAttribute("PicnicDone", nil)
			-- 🐦 어제 과자를 안 줬으면 비둘기 친밀도가 조금 줄어요
			if d.profile.pigeonFeeds > 0 and not d.pigeonFedToday and dayCycle.day > 1 then
				d.profile.pigeonFeeds = math.max(0, d.profile.pigeonFeeds - SalaryConfig.PIGEON_DECAY)
				publishCollection(player, d)
			end
			d.pigeonFedToday = false

			-- ⚡ 오늘의 의심도 속도: 기준 x1로 리셋 → 요일 + 어제 예약(회식·홍삼) 적용
			d.speed = 1
			d.speedLog = {}
			local weekdaySpeed = SalaryConfig.WeekdaySpeed[weekday.name]
			if weekdaySpeed then
				adjustSpeed(player, d, "weekday", true, weekdaySpeed.delta, weekdaySpeed.label)
			end
			-- 👔 너무 비싼 출근룩은 부장님 눈에 띄어요
			local outfitValue = 0
			for _, itemId in d.profile.outfitEquipped do
				local option = SalaryConfig.getOutfit(itemId)
				outfitValue += if option then option.price else 0
			end
			if SalaryConfig.OUTFIT_ENABLED and outfitValue >= SalaryConfig.OUTFIT_LUXURY then
				adjustSpeed(player, d, "luxury", true, SalaryConfig.OUTFIT_LUXURY_DELTA, "👔 명품 출근룩 (월급 많이 받나 봐?)")
			end
			for _, reserved in d.nextDayFactors do
				adjustSpeed(player, d, "reserved", true, reserved.delta, reserved.label)
			end
			d.nextDayFactors = {}
			-- 📅 오늘 휴가: 반차처럼 쉬어요 (안 들키고 업무·실적 통과, 농땡이 수입 없음) + 단지로 내보내요
			if onLeave(d) then
				daily(d).halfday = true
				daily(d).leave = true
				d.workSeconds = quotaOf(d)
				d.suspicion = 0
				d.nearMissUsed = true
				reserveSpeed(d, "vacation") -- 내일 아침: 개운해요
				pushNotice(player, "🏖️", "오늘은 휴가! 기본급은 그대로 나와요. 단지·옥상에서 푹 쉬어요.", "leave")
				task.delay(1.5, function()
					remotes.Notify:FireClient(player, "🏖️ 오늘은 휴가예요! 출근 안 해도 돼요. 기본급은 그대로 · 단지·옥상·사무실 어디든 자유롭게 놀아요!")
					local character = player.Character
					if character and office.commuteSpawn then
						character:PivotTo(office.commuteSpawn + Vector3.new(0, 3, 0))
					end
				end)
			end
			player:SetAttribute("SuspicionSpeed", d.speed)
			player:SetAttribute("SpeedLog", HttpService:JSONEncode(d.speedLog))
			if d.speed ~= 1 then
				local reasons = {}
				for _, entry in d.speedLog do
					table.insert(reasons, `{entry.label} {if entry.delta > 0 then "+" else ""}{string.format("%.2f", entry.delta)}`)
				end
				remotes.Notify:FireClient(player, `⚡ 오늘의 의심도 속도 x{string.format("%.2f", d.speed)} ({table.concat(reasons, ", ")})`)
			end
			updateBubble(player, "work")
			d.lunchWarned, d.lunchDue = false, nil
			d.lateTipped = false
			if office.commuteSpawn and player.Character and d.commuteWalk then
				-- 🚏 출근길 (아침에 "걸어서 출근"을 고른 사람만): 단지 버스 정류장에서 내 자리까지 (칼출근 보너스 / 지각)
				d.commute = nil
				commuteCount += 1
				local slot = commuteCount % 6
				task.spawn(function()
					local humanoid = getHumanoid(player)
					if humanoid and humanoid.SeatPart then
						for _, child in humanoid.SeatPart:GetChildren() do
							if child:IsA("Weld") and child.Name == "SeatWeld" then
								child:Destroy() -- (의자에 붙은 채 옮기면 의자까지 끌려와요)
							end
						end
						humanoid.Sit = false
						task.wait(0.1)
					end
					if player.Character then
						player.Character:PivotTo(office.commuteSpawn * CFrame.new((slot - 2.5) * 4, 0, 0))
						d.commute = true -- (정류장에 선 뒤부터 출근길이에요: 어제 앉아 있던 자리 때문에 바로 "출근 완료"가 되지 않게)
					end
				end)
				remotes.Notify:FireClient(player, `🚏 {weekday.name} 출근길! 지금은 8시 30분. 9시 10분까지 자리에 앉으면 칼출근 보너스, 9시 20분을 넘기면 지각! (부장님은 "{weekday.mood}")`)
			else
				d.commute = nil
				task.spawn(seatPlayer, player, d)
				remotes.Notify:FireClient(player, `🏢 {weekday.name} 출근! 오늘 부장님은 "{weekday.mood}"`)
			end
			arriveOrders(player, d) -- 🚚 어제 주문한 택배 도착
			reviewApi.dayStart(player, d, weekday) -- 📊 인사평가: 오늘 동료들이 걸 일 정하기
			player:SetAttribute("CorpCard", d.profile.rank >= SalaryConfig.CORP_CARD_RANK and not daily(d).corpCard) -- 💳 오늘 법인카드가 남았나

		end
	end)

	dayCycle:on("lunchStart", function()
		boss:goLunch()
		for player in data do
			remotes.Notify:FireClient(player, `🍚 점심시간! 부장님이 나갔어요. {SalaryConfig.clockText(SalaryConfig.LUNCH_END)}까지는 마음껏!`)
		end
	end)

	dayCycle:on("lunchEnd", function()
		boss:backFromLunch()
		for player, d in data do
			remotes.Notify:FireClient(player, `⚠️ {SalaryConfig.clockText(SalaryConfig.LUNCH_END)}! 부장님이 돌아왔어요!`)
			d.lunchDue = SalaryConfig.LUNCH_LATE -- 🍚 이때까지 단지에 남아 있으면 점심 지각
		end
	end)

	dayCycle:on("dayEnd", function()
		boss:leaveWork()
		for player, d in data do
			endActivity(d)
			if d.fired then
				continue
			end
			local profile = d.profile
			local rank = rankOf(d)
			local leaveToday = onLeave(d) -- 📅 (아래 근무일 번호가 바뀌기 전에)

			-- 명세서 항목
			local basePay = math.floor(rank.basePay * (if hasCert(d, "mba") then 1.1 else 1)) -- 🎓 MBA: 기본급 +10%
			local lines = { { label = (if leaveToday then "🏖️ 유급휴가 · 기본급 " else "기본급 ") .. `({rank.name})` .. (if hasCert(d, "mba") then " 🎓" else ""), amount = basePay } }
			for _, stateId in PAYSLIP_ORDER do
				local amount = d.today.earned[stateId] or 0
				if amount >= 1 then
					local minutes = math.floor((d.today.seconds[stateId] or 0) * GAME_MINUTES_PER_SECOND)
					table.insert(lines, { label = `{States[stateId].payLabel} ({minutes}분)`, amount = math.floor(amount) })
				end
			end
			if d.today.nearMiss > 0 then
				table.insert(lines, { label = "아슬아슬 보너스", amount = d.today.nearMiss })
			end
			if d.today.snackBonus > 0 then
				table.insert(lines, { label = `간식 완식 보너스 ({d.today.snacksEaten}개)`, amount = d.today.snackBonus })
			end
			if (d.today.patrolBonus or 0) > 0 then
				table.insert(lines, { label = `🔦 순찰 실적 ({d.today.patrolCatches or 0}명 지적)`, amount = d.today.patrolBonus })
			end
			if (d.today.meetingBonus or 0) > 0 then
				table.insert(lines, { label = `🎧 회의 활약 수당 ({d.today.meetingCount or 0}번)`, amount = d.today.meetingBonus })
			end
			if (d.today.webtoonBonus or 0) > 0 then
				table.insert(lines, { label = `📺 웹툰 완독 보너스 ({d.today.webtoonCount or 0}화)`, amount = d.today.webtoonBonus })
			end
			if (d.today.approvalCount or 0) > 0 then
				table.insert(lines, { label = `🖋️ 결재 실적 ({d.today.approvalCount}건 처리)`, amount = d.today.approvalBonus or 0 })
			end
			-- 🖋️ 이사부터: 퇴근 때까지 처리하지 않은 결재 서류 (반차 날은 봐줘요)
			if profile.rank >= SalaryConfig.APPROVAL_RANK and daily(d).halfday ~= true then
				local pending = SalaryConfig.APPROVAL_DAILY
				local docs = daily(d).approvals
				if typeof(docs) == "table" then
					pending = 0
					for _, doc in docs do
						if not doc.done then
							pending += 1
						end
					end
				end
				if pending > 0 then
					local late = math.floor(SalaryConfig.dailyTarget(profile.rank) * SalaryConfig.APPROVAL_LATE_RATE) * pending
					d.today.approvalBonus = (d.today.approvalBonus or 0) - late -- (실적 합계에도 반영)
					table.insert(lines, { label = `🖋️ 결재 지연 ({pending}건 미처리)`, amount = -late })
				end
			end
			if d.today.chatBonus > 0 then
				table.insert(lines, { label = `수다 완주 보너스 ({d.today.chatTopics}개)`, amount = d.today.chatBonus })
			end
			if d.today.eventBonus > 0 then
				table.insert(lines, { label = "돌발 이벤트 보너스", amount = d.today.eventBonus })
			end
			if d.today.caught > 0 then
				table.insert(lines, { label = `시말서 감봉 ({d.today.caught}회)`, amount = -d.today.caught * SalaryConfig.caughtPenalty(profile.rank) })
			end
			if auditReported(d) then
				table.insert(lines, {
					label = `📸 감사 보고서 (농땡이 {d.today.photos or 0}장 · 🪑빈자리 {d.today.emptyPhotos or 0}장, 경고 +1)`,
					amount = -SalaryConfig.caughtPenalty(profile.rank),
				})
				profile.warnings += 1 -- 📸 감사 보고서 = 경고 (3개면 해고)
			end
			local quota = quotaOf(d) -- (승진·해고로 직급이 바뀌기 전 기준)
			local quotaOk = d.workSeconds >= quota
			if not quotaOk then
				table.insert(lines, { label = "업무 미달 감봉", amount = -SalaryConfig.quotaPenalty(profile.rank) })
				profile.warnings += 1
			end
			-- 💰 하루 실적 목표 (사원부터): 기본급 빼고 오늘 번 돈 + 보너스 − 시말서 감봉
			local target = SalaryConfig.dailyTarget(profile.rank)
			local earned = math.floor(runningTotal(d))
			local targetOk = target <= 0 or earned >= target or daily(d).halfday == true -- 🏖️ 반차는 통과
			if not targetOk then
				table.insert(lines, { label = `실적 미달 감봉 ({earned}/{target}원)`, amount = -math.floor(target * SalaryConfig.TARGET_PENALTY_RATE) })
				profile.warnings += 1
			end

			-- 🌷 공원 정원 수당 (눈치물산에서만): 오늘 돌본 꽃이 자란 뒤 핀 화단 수로 계산해요
			do -- 🌷 공원 화단은 단지에 있어서 두 회사 모두 길러요
				growPark(player, d)
				local parkPay, bloomedBeds, flowerKinds, parkFull = SalaryConfig.parkBonus(profile.parkBeds)
				if parkPay > 0 then
					table.insert(lines, {
						label = `🌷 공원 정원 수당 (활짝 {bloomedBeds}곳 · {flowerKinds}종` .. (if parkFull then " · 🌈 정원 완성!)" else ")"),
						amount = parkPay,
					})
				end
			end

			-- 📊 인사평가: 오늘 점수 (금요일이면 순위 발표 → 성과급·감봉 줄이 붙어요)
			local reviewLines, reviewXp, reviewNote = {}, 0, nil
			if not leaveToday then -- (📅 휴가 날은 인사평가에 안 들어가요)
				reviewLines, reviewXp, reviewNote = reviewApi.settle(player, d, {
				-- (적발 감봉은 빼지 않은 금액으로: 적발은 태도 점수에서 이미 깎여요. 실적까지 깎으면 이중 벌이에요)
				earned = earned + d.today.caught * SalaryConfig.caughtPenalty(profile.rank),
				target = target,
				basePay = rank.basePay,
				quotaOk = quotaOk,
				halfday = daily(d).halfday == true,
				audit = auditReported(d),
				bossAway = boss.awayToday == true or sleepDay == dayCycle.day,
				})
			end
			for _, line in reviewLines do
				table.insert(lines, line)
			end

			local dayTotal = 0
			for _, line in lines do
				dayTotal += line.amount
			end
			profile.money = math.max(0, profile.money + dayTotal)
			profile.xp += math.max(0, dayTotal) + reviewXp
			d.today.settled = true
			local ripened = growGarden(d) -- 🌱 오늘 물 준 화분이 자라요
			if ripened > 0 then
				pushNotice(player, "🌱", `옥상 텃밭 {ripened}개가 다 익었어요! 수확해요`, "garden")
			end
			-- 📅 연차 쌓기: 출근한 날만 (휴가 날은 안 쌓여요)
			if not leaveToday and profile.warnings < SalaryConfig.MAX_WARNINGS then -- (해고되는 날은 빼요)
				profile.leaveProgress = (profile.leaveProgress or 0) + 1
				if profile.leaveProgress >= SalaryConfig.leaveEvery(profile.rank) then
					profile.leaveProgress = 0
					if (profile.leaveDays or 0) < SalaryConfig.LEAVE_MAX then
						profile.leaveDays = (profile.leaveDays or 0) + 1
						pushNotice(player, "📅", `연차 1일이 생겼어요! (지금 {profile.leaveDays}일 · 메뉴 📅에서 신청)`, "leave")
					end
				end
			end
			profile.stats.days += 1
			player:SetAttribute("GymSets", 0) -- 📅 내일은 다시 운동 0/3부터
			-- ⏳ 기한이 끝난 사무용품은 오늘로 끝 (내일 출근 때부터 효과 없음)
			local ended = expireItems(d)
			do
				local lastDay = {} -- ⏳ 내일이 마지막 날인 물건 → 🔔 알림
				for _, item in SalaryConfig.Items do
					if not item.consumable and itemDaysLeft(d, item.id) == 1 then
						table.insert(lastDay, `{item.emoji} {item.name}`)
					end
				end
				if #lastDay > 0 then
					pushNotice(player, "⏳", `내일이 마지막 날: {table.concat(lastDay, ", ")}`, "item")
				end
			end
			if #ended > 0 then
				buildDeskItems(d)
				task.delay(6, function()
					if player.Parent then
						remotes.Notify:FireClient(player, `⏳ 기한 끝: {table.concat(ended, ", ")}`)
					end
				end)
			end

			-- 업적
			if d.today.caught == 0 and not auditReported(d) and events.todayId == "audit" then
				unlockAchievement(player, d, "audit_survivor")
			end
			if d.today.caught == 0 and quotaOk and d.today.nearMiss > 0 then
				unlockAchievement(player, d, "perfect_day")
			end
			if profile.money >= 100000 then
				unlockAchievement(player, d, "rich")
			end

			-- 해고 또는 승진
			local fired = profile.warnings >= SalaryConfig.MAX_WARNINGS
			local promotedTo: string? = nil
			local rankBefore = profile.rank
			local ending = nil -- 👑 이번 정산에서 본 엔딩
			if fired then
				fire(player, d)
			else
				while Ranks[profile.rank + 1] and profile.xp >= Ranks[profile.rank + 1].xp do
					profile.rank += 1
					promotedTo = Ranks[profile.rank].name
				end
				if promotedTo then
					profile.warnings = 0 -- 승진하면 경고도 깨끗하게
					pushNotice(player, "🎉", `{promotedTo}(으)로 승진했어요!`, "promotion")
					if profile.rank >= 4 then
						unlockAchievement(player, d, "rank_daeri")
					end
					if profile.rank >= 8 then
						unlockAchievement(player, d, "rank_isa")
					end
					-- 👏 승진식: 사무실 동료들이 한마디씩 축하해 줘요
					pcall(function()
						local cheers = { "👏 승진 축하해요!", "🎉 한턱 쏘세요!", "👏👏 축하드려요!", "🥳 드디어!" }
						for index, c in coworkers.list() do
							Npc.say(c.model, cheers[(index - 1) % #cheers + 1], 6)
						end
					end)
					-- 👑 사장 취임 = "전설의 루팡" 엔딩 (처음 한 번만. 그 뒤에도 계속 근무해요)
					if profile.rank >= #Ranks and not profile.endings.legend then
						profile.endings.legend = profile.stats.days
						unlockAchievement(player, d, "ending_legend")
						pushNotice(player, "👑", "사장 취임! 엔딩 \"전설의 루팡\"을 봤어요.", "ending")
						local grade = SalaryConfig.endingGrade(profile.stats.days, profile.stats.caught)
						ending = {
							id = "legend",
							grade = grade.grade,
							gradeLabel = grade.label,
							days = profile.stats.days,
							caught = profile.stats.caught,
							nearMiss = profile.stats.nearMiss,
							fired = profile.stats.fired,
							xp = math.floor(profile.xp),
						}
					end
				end
			end
			publishCollection(player, d)

			remotes.Payslip:FireClient(player, {
				day = dayCycle.day,
				weekday = dayCycle:weekday().name,
				lines = lines,
				dayTotal = dayTotal,
				total = math.floor(profile.money),
				warnings = profile.warnings,
				quotaOk = quotaOk,
				targetOk = targetOk,
				target = target,
				earned = earned,
				workSeconds = math.floor(d.workSeconds),
				quota = quota,
				fired = fired,
				stockProfit = math.floor(d.today.stockProfit),
				promotedTo = promotedTo,
				promotedFrom = if promotedTo then Ranks[rankBefore].name else nil, -- 📜 승진식 사령장용
				promotedRank = if promotedTo then profile.rank else nil,
				promotedFromRank = if promotedTo then rankBefore else nil,
				ending = ending,
				reviewNote = reviewNote, -- 📊 인사평가 발표 (금요일)
				-- 🏢 새 직급이면 더 큰 회사에서 스카우트 제의가 와요
				moveTo = if not fired and SalaryConfig.companyForRank(profile.rank).id ~= office.companyId
					then SalaryConfig.companyForRank(profile.rank).name
					else nil,
				rankName = Ranks[profile.rank].name,
			})
			publish(player, d)
			task.spawn(save, player, d)
		end
	end)

	---------------------------------------------------------------- 플레이어 받기 (반드시 맨 마지막!)
	-- Read-only snapshot: internal precision and counters are not inferred from warning changes.
	if require(ReplicatedStorage.Shared.SalarySimulation).enabled() then
		Employees.simulationSnapshot = function(player: Player)
			local d = data[player]
			if not d then return nil end
			return {
				state = d.state, action = d.deskAction, suspicion = d.suspicion,
				speed = d.speed, caught = d.today.caught, earned = runningTotal(d),
				workSeconds = d.workSeconds, warnings = d.profile.warnings,
				rank = d.profile.rank, xp = d.profile.xp, bank = d.profile.money,
				fired = d.fired, nearMiss = d.today.nearMiss,
				today = d.today, review = player:GetAttribute("Review"),
			}
		end
	end
	-- 위의 "하루 일정"(출근하면 부장님 등장) 같은 기능을 모두 연결한 다음에 플레이어를 받아요.
	-- 먼저 받으면 첫날 출근 신호를 놓쳐서 부장님이 점심 끝날 때까지 안 나오는 버그가 있었어요.
	Players.PlayerAdded:Connect(onPlayerAdded)
	for _, player in Players:GetPlayers() do
		task.spawn(onPlayerAdded, player)
	end
end

return Employees
