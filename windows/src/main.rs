#![windows_subsystem = "windows"]

fn main() {
    if std::env::args().any(|a| a == "--doctor") {
        return blueski::app::doctor();
    }
    blueski::app::run();
}
