//! Headless per-frame CPU cost of large views in egui.
//! Probe for docs/research/ui-virtualization/immediate-mode-large-views.md.
//! Usage: egui-probe <scenario> <N>
use std::collections::HashSet;
use std::time::Instant;

const FANOUT: usize = 16;

struct Tree { labels: Vec<String>, n: usize }
impl Tree {
    fn new(n: usize) -> Self {
        let labels = (0..n).map(|i| if Self::has_kids_n(i, n) { format!("dir_{i}") } else { format!("file_{i}.rs") }).collect();
        Tree { labels, n }
    }
    fn has_kids_n(i: usize, n: usize) -> bool { i * FANOUT + 1 < n }
    fn has_kids(&self, i: usize) -> bool { Self::has_kids_n(i, self.n) }
    fn kids(&self, i: usize) -> std::ops::Range<usize> { (i * FANOUT + 1)..((i * FANOUT + FANOUT + 1).min(self.n)) }
}

fn flatten(t: &Tree, open: &dyn Fn(usize) -> bool, out: &mut Vec<(u32, u16)>) {
    out.clear();
    let mut stack: Vec<(usize, u16)> = vec![(0, 0)];
    while let Some((i, d)) = stack.pop() {
        out.push((i as u32, d));
        if t.has_kids(i) && open(i) {
            for k in t.kids(i).rev() { stack.push((k, d + 1)); }
        }
    }
}

fn nested(ui: &mut egui::Ui, t: &Tree, i: usize, open_all: bool) {
    if t.has_kids(i) {
        egui::CollapsingHeader::new(&t.labels[i]).id_salt(i).default_open(open_all).show(ui, |ui| {
            for k in t.kids(i) { nested(ui, t, k, open_all); }
        });
    } else {
        ui.label(&t.labels[i]);
    }
}

fn input() -> egui::RawInput {
    egui::RawInput {
        screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1280.0, 800.0))),
        ..Default::default()
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let scenario = args[1].as_str();
    let n: usize = args[2].parse().unwrap();
    let frames: usize = args.get(3).map(|s| s.parse().unwrap()).unwrap_or_else(|| (2_000_000 / n).clamp(8, 200));
    let ctx = egui::Context::default();
    let t = Tree::new(n);
    let labels: Vec<String> = (0..n).map(|i| format!("Row {i} of {n}: some_file_name.rs")).collect();
    let mut flat: Vec<(u32, u16)> = Vec::new();
    let open: HashSet<usize> = (0..n).filter(|&i| t.has_kids(i)).collect();
    let mut flatten_ns = Vec::new();
    let t0 = Instant::now();
    flatten(&t, &|i| open.contains(&i), &mut flat);
    flatten_ns.push(t0.elapsed().as_nanos());
    let row_h = 18.0f32;
    let mut run_ns = Vec::new();
    let mut tess_ns = Vec::new();
    let mut shapes = 0usize;
    let mut galleys = 0usize;
    for f in 0..frames {
        let scroll_off = match scenario {
            "rows_scroll_page" | "tree_rows_scroll_page" => Some((f as f32) * 800.0),
            "rows_scroll_line" => Some((f as f32) * (row_h + 3.0)),
            _ => None,
        };
        let s = Instant::now();
        let out = ctx.run_ui(input(), |ui| {
            let mut sa = egui::ScrollArea::vertical().auto_shrink(false);
            if let Some(o) = scroll_off { sa = sa.vertical_scroll_offset(o); }
            match scenario {
                "flat_show" => { sa.show(ui, |ui| { for l in &labels { ui.label(l); } }); }
                "rows" | "rows_scroll_page" | "rows_scroll_line" => {
                    sa.show_rows(ui, row_h, n, |ui, r| { for i in r { ui.label(&labels[i]); } });
                }
                "tree_nested_open" => { sa.show(ui, |ui| nested(ui, &t, 0, true)); }
                "tree_nested_closed" => { sa.show(ui, |ui| nested(ui, &t, 0, false)); }
                "tree_rows" | "tree_rows_scroll_page" => {
                    sa.show_rows(ui, row_h, flat.len(), |ui, r| {
                        for &(i, d) in &flat[r] {
                            ui.horizontal(|ui| {
                                ui.add_space(d as f32 * 14.0);
                                if t.has_kids(i as usize) { ui.label("▾"); }
                                ui.label(&t.labels[i as usize]);
                            });
                        }
                    });
                }
                _ => panic!("scenario"),
            }
        });
        run_ns.push(s.elapsed().as_nanos());
        shapes = out.shapes.len();
        let s2 = Instant::now();
        let prims = ctx.tessellate(out.shapes, out.pixels_per_point);
        tess_ns.push(s2.elapsed().as_nanos());
        std::hint::black_box(prims);
        galleys = ctx.fonts(|fo| fo.num_galleys_in_cache());
    }
    let med = |v: &[u128]| { let mut w = v[1.min(v.len()-1)..].to_vec(); w.sort(); w[w.len()/2] as f64 / 1e3 };
    println!("{scenario}\tN={n}\tframes={frames}\tvisible_rows={}\tfirst_us={:.0}\tsecond_us={:.0}\tmedian_us={:.1}\ttess_median_us={:.1}\tshapes={shapes}\tgalleys_cached={galleys}\tflatten_us={:.0}",
        flat.len(), run_ns[0] as f64/1e3, run_ns.get(1).copied().unwrap_or(0) as f64/1e3, med(&run_ns), med(&tess_ns), flatten_ns[0] as f64/1e3);
}
