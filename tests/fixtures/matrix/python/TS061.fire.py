from django.db import models


def bump(page):
    page.views += 1
    page.save()
