# TEMPLATE: not yet built in CI on Fedora. Check it with `rpmbuild -ba` and `rpmlint` before you publish it.
# Taipo for Linux: native IBus engine + Fcitx5 addon on the Rust core. No model weights are included:
# after install, each user runs `taipo-setup model install --model-path <k2t-v42-int8.tpk>`, then
# `taipo-setup enable`.
Name:           taipo
Version:        0.2.0
Release:        1%{?dist}
Summary:        Dachen Zhuyin + English mixed input method (native Key2Text core)
License:        Apache-2.0
URL:            https://taipo.dev
# Replace with the release source tarball when one is published.
Source0:        https://example.invalid/taipo-%{version}.tar.gz
ExclusiveArch:  x86_64
BuildRequires:  cargo rust gcc gcc-c++ make cmake pkgconfig(ibus-1.0) pkgconfig(gio-unix-2.0) fcitx5-devel

%description
Taipo types Dachen Zhuyin and English in one stream and converts whole sentences with Key2Text.

%package -n taipo-ibus
Summary:        Taipo input method for IBus
Requires:       ibus python3 python3-gobject gtk4 libadwaita

%description -n taipo-ibus
Native IBus engine, taipo-setup and the Taipo Settings app.

%package -n fcitx5-taipo
Summary:        Taipo input method for Fcitx5
Requires:       fcitx5 taipo-ibus = %{version}-%{release}

%description -n fcitx5-taipo
Fcitx5 addon on the same native core as the Taipo IBus engine.

%prep
%autosetup -n taipo-%{version}

%build
cd linux
(cd rust && cargo build --release --locked)
make -C ibus CORE=../rust/target/release
cmake -S fcitx5 -B fcitx5/cbuild -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=%{_prefix} \
  -DTAIPO_CORE_DIR=$PWD/rust/target/release
cmake --build fcitx5/cbuild

%check
cd linux/rust && cargo test --release --locked

%install
cd linux
L=%{buildroot}%{_prefix}/lib/taipo
install -d $L/bin $L/src/taipo_linux $L/data $L/lib $L/libexec %{buildroot}%{_bindir}
install -m755 bin/ibus-engine-taipo bin/taipo-settings bin/taipo-setup bin/taipo-uninstall bin/taipo-models \
  bin/taipo-bootstrap bin/taipo-voice-helper $L/bin/
install -m644 bin/_taipo-python $L/bin/
install -m755 ibus/taipo-ibus-engine $L/libexec/
install -m644 rust/target/release/libtaipo_core.so $L/lib/
install -m644 src/taipo_linux/*.py $L/src/taipo_linux/
install -m644 ../Sources/TaipoCore/Resources/zh.tsv data/taipo-settings.desktop.in data/dev.taipo.Settings.svg $L/data/
install -d %{buildroot}%{_datadir}/ibus/component %{buildroot}%{_datadir}/applications \
  %{buildroot}%{_datadir}/icons/hicolor/scalable/apps
sed -e "s#@ROOT@#%{_prefix}/lib/taipo#g" -e "s#@VERSION@#%{version}#g" component/taipo.xml.in \
  > %{buildroot}%{_datadir}/ibus/component/taipo.xml
sed -e "s#@ROOT@#%{_prefix}/lib/taipo#g" data/taipo-settings.desktop.in \
  > %{buildroot}%{_datadir}/applications/dev.taipo.Settings.desktop
install -m644 data/dev.taipo.Settings.svg %{buildroot}%{_datadir}/icons/hicolor/scalable/apps/
for b in taipo-settings taipo-setup taipo-uninstall taipo-models taipo-bootstrap; do
  ln -s ../lib/taipo/bin/$b %{buildroot}%{_bindir}/$b
done
DESTDIR=%{buildroot} cmake --install fcitx5/cbuild

%post -n taipo-ibus
echo "Taipo installed. As your desktop user (no sudo), run once: taipo-setup enable"

%files -n taipo-ibus
%license LICENSE
%{_prefix}/lib/taipo
%{_bindir}/taipo-*
%{_datadir}/ibus/component/taipo.xml
%{_datadir}/applications/dev.taipo.Settings.desktop
%{_datadir}/icons/hicolor/scalable/apps/dev.taipo.Settings.svg

%files -n fcitx5-taipo
%license LICENSE
%{_libdir}/fcitx5/fcitx5-taipo.so
%{_datadir}/fcitx5/addon/taipo.conf
%{_datadir}/fcitx5/inputmethod/taipo.conf

%changelog
* Tue Dec 15 2026 Taipo <hello@taipo.dev> - 0.2.0-1
- Template package: native core, IBus engine, Fcitx5 addon, taipo-setup.
