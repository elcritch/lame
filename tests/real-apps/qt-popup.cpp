#include <QtWidgets/QApplication>
#include <QtWidgets/QMenu>
#include <QtWidgets/QWidget>
#include <QtGui/QKeyEvent>
#include <QtGui/QMouseEvent>
#include <QtGui/QPainter>
#include <cstdio>

class Window : public QWidget {
public:
  Window() : menu(this) {
    setWindowTitle("LAME Qt6 popup smoke");
    setWindowFlags(Qt::Window | Qt::FramelessWindowHint);
    setFocusPolicy(Qt::StrongFocus);
    resize(260, 190);
    auto *choice = menu.addAction("Choice");
    menu.addAction("Other");
    connect(choice, &QAction::triggered, [] { std::puts("APP menu-action Choice"); });
    connect(&menu, &QMenu::aboutToHide, [] { std::puts("APP menu-closed"); });
  }

protected:
  void mousePressEvent(QMouseEvent *event) override {
    if (event->button() == Qt::RightButton) {
      std::puts("APP menu-open");
      menu.popup(event->globalPosition().toPoint());
      event->accept();
    } else {
      std::printf("APP button %d\n", int(event->button()));
      QWidget::mousePressEvent(event);
    }
  }

  void keyPressEvent(QKeyEvent *event) override {
    if (event->key() == Qt::Key_M) {
      if (isMaximized())
        showNormal();
      else
        showMaximized();
      event->accept();
    } else {
      std::printf("APP key %d\n", event->key());
      QWidget::keyPressEvent(event);
    }
  }

  void changeEvent(QEvent *event) override {
    QWidget::changeEvent(event);
    if (event->type() == QEvent::WindowStateChange)
      std::printf("APP maximized %d\n", int(isMaximized()));
    if (event->type() == QEvent::ActivationChange)
      std::printf("APP focused %d\n", int(isActiveWindow()));
  }

  void paintEvent(QPaintEvent *) override {
    QPainter painter(this);
    painter.fillRect(rect(), QColor("#23447a"));
    painter.setPen(Qt::white);
    painter.drawText(rect(), Qt::AlignCenter, "Qt 6 popup smoke");
  }

private:
  QMenu menu;
};

int main(int argc, char **argv) {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  QApplication app(argc, argv);
  Window window;
  window.show();
  return app.exec();
}
