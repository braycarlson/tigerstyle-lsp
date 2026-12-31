from django.db.models import F


def bump(page):
    page.views = F("views") + 1
    page.save(update_fields=["views"])
