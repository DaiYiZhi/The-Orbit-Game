extends RefCounted
## The editable suffix and a confirmation in transit have separate lifetimes.
var _sent:Dictionary={}
var _starts:Dictionary={}

func record(request:String,pilot:String,mode:String,review:Dictionary,edit_version:int) -> void:
	if request=="":
		return
	_sent={"request":request,"pilot":pilot,"mode":mode,"version":edit_version,
		"plan_id":review.plan_id,"revision":review.revision,"end_s":review.end_s,
		"total_fuel_kg":review.get("total_fuel_kg",0.),"torch":review.get("torch",false),
		"boost_end_s":review.get("boost_end_s",0.),"brake_start_s":review.get("brake_start_s",0.),
		"encounters":review.get("encounters",[]).duplicate(true)}

func resolve(request:String,plan:Dictionary) -> Dictionary:
	var sent:=_sent
	_sent={}
	if sent.is_empty() or request!=sent.request or plan.get("body_id")!=sent.pilot or plan.get("plan_id")!=sent.plan_id or plan.get("revision")!=sent.revision:
		return {}
	var starts:Dictionary={}
	for node in plan.nodes:
		starts[node.id]=node.at_s
	_starts[plan.body_id]=starts
	return sent

func reserved(body:String,id:String,boundary:=INF) -> bool:
	return _starts.get(body,{}).get(id,INF)<boundary

## A saved node can keep its ID while editing the same future suffix.
## Only collisions with an immutable prefix need a fresh identity.
func prepare_copy(body:String,nodes:Array,boundary:float,allocate:Callable) -> bool:
	var used:Dictionary={}
	for node in nodes:
		used[node.id]=true
	var changed:=false
	for node in nodes:
		if not reserved(body,node.id,boundary):
			continue
		var id:String=allocate.call()
		while used.has(id) or reserved(body,id):
			id=allocate.call()
		used[id]=true
		node.id=id
		changed=true
	return changed
