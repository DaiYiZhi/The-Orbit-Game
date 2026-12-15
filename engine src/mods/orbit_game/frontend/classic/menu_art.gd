extends RefCounted
## All coordinates are logical canvas pixels, except backdrop ratios and phase.
var palette := {}
var backdrop := {}
var art := {}
var words := {}
var elapsed := 0.
var altitudes := []
var backdrop_image: Texture2D


func setup(config: Dictionary) -> void:
	backdrop = config.background
	art = config.art
	words = config.text
	for name in config.palette:
		palette[name] = Color(config.palette[name])


func ink(key: String) -> Color:
	return palette[key] if palette.has(key) else Color(key)


static func vector(pair: Array) -> Vector2:
	return Vector2(pair[0],pair[1])


func background(canvas: Control) -> void:
	var size := canvas.size
	var bg := backdrop
	canvas.draw_rect(Rect2(Vector2.ZERO,size),palette.sky)
	var horizon := size*vector(bg.center)
	var radius: float = size.y*bg.radius
	if bg.planet:
		canvas.draw_circle(horizon,radius,palette.planet,true,-1.,true)
		canvas.draw_arc(horizon,radius,PI,TAU,384,palette.rim,bg.line_width,true)
	if backdrop_image:
		var dimensions := backdrop_image.get_size()
		var factor := maxf(size.x/dimensions.x,size.y/dimensions.y)
		canvas.draw_texture_rect(backdrop_image,Rect2((size-dimensions*factor)*.5,dimensions*factor),false,Color(Color.WHITE,bg.image_alpha))
	if bg.stars:
		var stars := RandomNumberGenerator.new()
		stars.seed = int(bg.seed)
		for i in mini(6000,int(size.x*size.y/bg.area_per_star)):
			var uv := Vector2(stars.randf(),stars.randf())
			var alpha := stars.randf_range(bg.star_alpha[0],bg.star_alpha[1])*smoothstep(bg.star_fade[0],bg.star_fade[1],uv.x)
			var dot := stars.randf_range(bg.star_radius[0],bg.star_radius[1])
			if (not bg.planet or (uv*size).distance_to(horizon)>radius) and alpha>0.:
				canvas.draw_circle(uv*size,dot,Color(palette.stars,alpha),true,-1.,true)
	for i in int(bg.orbits):
		var path := PackedVector2Array()
		var scale := vector(bg.orbit_size)+vector(bg.orbit_step)*i
		var center := vector(bg.orbit_center)
		for j in 193:
			var a := lerpf(PI,TAU,j/192.)
			path.append(size*(center+(Vector2(cos(a),sin(a))*scale).rotated(deg_to_rad(bg.tilt_deg))))
		var line := Color(palette.orbit,maxf(0.,bg.orbit_alpha-bg.orbit_fade*i))
		canvas.draw_polyline(path,line,bg.line_width,true)
		if bg.markers:
			var phase := fposmod(bg.marker_phase+bg.marker_spacing*i+elapsed*bg.marker_speed,1.)
			var theta := lerpf(PI,TAU,phase)
			var at := size*(center+(Vector2(cos(theta),sin(theta))*scale).rotated(deg_to_rad(bg.tilt_deg)))
			canvas.draw_arc(at,6.,0.,TAU,24,line,bg.line_width,true)
			canvas.draw_circle(at,2.,palette.dot,true,-1.,true)


func draw(canvas: Control) -> void:
	var kind: String = canvas.get_meta("art")
	if kind=="histogram":
		histogram(canvas)
		return
	var globe := kind=="globe"
	var c := canvas.size*.5
	var r: float = art.globe_radius if globe else art.logo_radius
	var color := ink(canvas.get_meta("ink","text"))
	if globe:
		var divisions := int(art.globe_divisions)
		for i in range(1,divisions):
			var angle := PI*(float(i)/divisions-.5)
			var lat := PackedVector2Array()
			var lon := PackedVector2Array()
			for j in 61:
				var a := j*PI/60.
				lat.append(c+Vector2(cos(angle)*cos(a),sin(angle)).rotated(deg_to_rad(art.globe_tilt_deg))*r)
				lon.append(c+Vector2(sin(angle)*sin(a),cos(a)).rotated(deg_to_rad(art.globe_tilt_deg))*r)
			canvas.draw_polyline(lat,palette.edge,1.,true)
			canvas.draw_polyline(lon,palette.edge,1.,true)
		for i in int(art.ticks):
			var d := Vector2.RIGHT.rotated(i*TAU/art.ticks)
			canvas.draw_line(c+d*(r+10.),c+d*(r+(16. if i%6==0 else 12.)),palette.edge,1.)
	canvas.draw_arc(c,r,0.,TAU,96,color,art.line_width,true)
	var orbit := PackedVector2Array()
	var scale := vector(art.ring_size)*r
	var tilt := deg_to_rad(art.ring_tilt_deg)
	for i in 121:
		var a := TAU*i/120.
		orbit.append(c+(Vector2(cos(a),sin(a))*scale).rotated(tilt))
	canvas.draw_polyline(orbit,color,art.line_width,true)
	var phase: float = (art.marker_phase+elapsed*art.marker_speed)*TAU
	canvas.draw_circle(c+(Vector2(cos(phase),sin(phase))*scale).rotated(tilt),4. if globe else 3.,palette.accent,true,-1.,true)


func histogram(chart: Control) -> void:
	if altitudes.is_empty():
		return
	var bins := int(art.bins)
	var unit: float = art.altitude_step
	var low := floorf(altitudes.min()/unit)*unit
	var step := maxf(1.,ceilf((altitudes.max()-low)/(unit*bins))*unit)
	var counts := PackedInt32Array()
	counts.resize(bins)
	for value in altitudes:
		counts[clampi(int((value-low)/step),0,bins-1)] += 1
	var high := 1
	for n in counts:
		high = maxi(high,n)
	var font := chart.get_theme_default_font()
	var px := int(art.chart_font_size)
	var bin_width := minf(chart.size.x*.48,px*10.)
	var available := maxf(1.,chart.size.x-bin_width-px*3.)
	for i in bins:
		var y := chart.size.y*(i+.7)/bins
		var label: String = words.range.format({"low":String.num(low+i*step),"high":String.num(low+(i+1)*step)})
		chart.draw_string(font,Vector2(0,y),label,0,bin_width,px,palette.muted)
		var marks := mini(counts[i],maxi(1,int(available/art.bar_width)))
		for j in marks:
			var x := bin_width+available*counts[i]/high*j/marks
			chart.draw_line(Vector2(x,y-px*.76),Vector2(x,y),ink(chart.get_meta("ink","text")),art.bar_width)
		chart.draw_string(font,Vector2(chart.size.x-px*2.6,y),str(counts[i]),0,px*2.6,px,palette.text)
