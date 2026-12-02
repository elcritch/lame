#include <gtk/gtk.h>
#include <stdio.h>

static void menu_choice(GtkMenuItem *item, gpointer app) {
  (void)item;
  (void)app;
  puts("APP menu-action Choice");
}

static void menu_closed(GtkWidget *menu, gpointer app) {
  (void)app;
  puts("APP menu-closed");
  gtk_widget_destroy(menu);
}

static gboolean root_click(GtkWidget *root, GdkEventButton *event, gpointer app) {
  (void)app;
  if (event->button == GDK_BUTTON_SECONDARY) {
    GtkWidget *menu = gtk_menu_new();
    GtkWidget *choice = gtk_menu_item_new_with_label("Choice");
    GtkWidget *other = gtk_menu_item_new_with_label("Other");
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), choice);
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), other);
    gtk_menu_attach_to_widget(GTK_MENU(menu), root, NULL);
    g_signal_connect(choice, "activate", G_CALLBACK(menu_choice), NULL);
    g_signal_connect(menu, "selection-done", G_CALLBACK(menu_closed), NULL);
    gtk_widget_show_all(menu);
    puts("APP menu-open");
    gtk_menu_popup_at_pointer(GTK_MENU(menu), (GdkEvent *)event);
    return TRUE;
  }
  printf("APP button %u\n", event->button);
  return FALSE;
}

static gboolean root_key(GtkWidget *root, GdkEventKey *event, gpointer app) {
  (void)app;
  if (event->keyval == GDK_KEY_m) {
    const GdkWindowState state = gdk_window_get_state(gtk_widget_get_window(root));
    if (state & GDK_WINDOW_STATE_MAXIMIZED)
      gtk_window_unmaximize(GTK_WINDOW(root));
    else
      gtk_window_maximize(GTK_WINDOW(root));
    return TRUE;
  }
  printf("APP key %u\n", event->keyval);
  return FALSE;
}

static gboolean window_state(GtkWidget *root, GdkEventWindowState *event, gpointer app) {
  (void)root;
  (void)app;
  if (event->changed_mask & GDK_WINDOW_STATE_MAXIMIZED)
    printf("APP maximized %d\n", !!(event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED));
  if (event->changed_mask & GDK_WINDOW_STATE_FOCUSED)
    printf("APP focused %d\n", !!(event->new_window_state & GDK_WINDOW_STATE_FOCUSED));
  return FALSE;
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  gtk_init(&argc, &argv);
  GtkWidget *root = gtk_window_new(GTK_WINDOW_TOPLEVEL);
  gtk_window_set_title(GTK_WINDOW(root), "LAME GTK3 popup smoke");
  gtk_window_set_decorated(GTK_WINDOW(root), FALSE);
  gtk_window_set_default_size(GTK_WINDOW(root), 260, 190);
  gtk_container_add(GTK_CONTAINER(root), gtk_label_new("GTK 3 popup smoke"));
  gtk_widget_add_events(root, GDK_BUTTON_PRESS_MASK | GDK_KEY_PRESS_MASK);
  g_signal_connect(root, "button-press-event", G_CALLBACK(root_click), NULL);
  g_signal_connect(root, "key-press-event", G_CALLBACK(root_key), NULL);
  g_signal_connect(root, "window-state-event", G_CALLBACK(window_state), NULL);
  g_signal_connect(root, "destroy", G_CALLBACK(gtk_main_quit), NULL);
  gtk_widget_show_all(root);
  gtk_main();
  return 0;
}
