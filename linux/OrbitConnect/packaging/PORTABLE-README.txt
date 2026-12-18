Orbit Connect для Linux

Для запуска нужны Python 3.10 или новее, GTK 3, Qt 6 и AppIndicator.

Debian и Ubuntu:
  sudo apt install python3 python3-gi python3-pyqt6 libqt6svg6 gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 libsecret-tools iproute2

Arch Linux:
  sudo pacman -S --needed python python-gobject python-pyqt6 qt6-svg gtk3 libayatana-appindicator libsecret iproute2

Запуск:
  ./orbit-connect

Для обычной установки используйте пакет .deb или .pkg.tar.zst из релиза Orbit Connect.

Распакуйте OrbitConnect в отдельную папку в домашнем каталоге. При обновлении рядом создаётся резервная копия OrbitConnect-backup-*/OrbitConnect.
