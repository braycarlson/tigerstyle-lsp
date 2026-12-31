def recent(user):
    return Order.objects.filter(user=user).order_by("-created_at")[:10]
