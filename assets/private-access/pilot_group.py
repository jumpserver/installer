"""Run in Core's manage.py shell, scoped to a single named user in the default organization."""
import os
from uuid import NAMESPACE_URL, uuid5

from django.db import transaction

from orgs.models import Organization
from orgs.utils import tmp_to_org
from users.models import User, UserGroup


def pilot_group():
    org = Organization.default()
    with transaction.atomic(), tmp_to_org(org):
        user = User.objects.get(username=os.environ["PILOT_USER"], is_active=True, is_service_account=False)
        group_id = uuid5(NAMESPACE_URL, f"jumpserver:private-access:pilot:{org.pk}:{user.pk}")
        group, _ = UserGroup.objects.get_or_create(
            pk=group_id, defaults={"name": f"Private access · {user.username}", "org_id": org.pk},
        )
        if str(group.org_id) != str(org.pk) or group.users.exclude(pk=user.pk).exists():
            raise ValueError("Unexpected members in pilot group. Select an existing group explicitly.")
        user.groups.add(group)
        return group.pk


print(pilot_group())
