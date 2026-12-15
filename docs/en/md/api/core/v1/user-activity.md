# User Activity

Provides the same information as the User Changes report
(`page.cgi?id=user_activity.html`): the bugs filed, comments made, attachments
added and changes to bugs made by one or more users.

## Get User Activity

Gets the activity of one or more users within a period of time.

**Request**

``` text
GET /rest/bmo/user_activity?who=(login)&from=(datetime)
```

This method requires an authenticated user.

To get the activity of two users during June 2026:

``` text
GET /rest/bmo/user_activity?who=user@example.com&who=other@example.com&from=2026-06-01T00:00:00Z&to=2026-06-30T23:59:59Z
```

| name     | type     | description |
|----------|----------|-------------|
| **who**  | string   | The login name of a user. To get the activity of several users, repeat the parameter or separate the login names with commas. |
| **from** | datetime | Only return activity on or after this time. |
| to       | datetime | Only return activity on or before this time. Defaults to now. |

Datetimes without a timezone are interpreted as UTC. The period between `from`
and `to` cannot be longer than 365 days.

Only activity on bugs, comments, attachments and fields that you can see is
returned.

**Response**

``` js
{
  "operations": [
    {
      "bug_id": 35,
      "when": "2026-06-02T19:12:17Z",
      "who": "user@example.com",
      "changes": [
        {
          "field_name": "id",
          "removed": "(new bug)",
          "added": "Crash when opening a new tab"
        }
      ]
    },
    {
      "bug_id": 35,
      "when": "2026-06-03T08:40:02Z",
      "who": "user@example.com",
      "changes": [
        {
          "field_name": "longdesc",
          "removed": "",
          "added": "",
          "comment_id": 1234,
          "comment_count": 1
        },
        {
          "field_name": "priority",
          "removed": "P2",
          "added": "P1"
        }
      ]
    }
  ]
}
```

`operations` (array) Operation objects, ordered by time. Each one holds the
changes a user made to a bug at the same time:

| name | type | description |
|----|----|----|
| bug_id | int | The ID of the bug. |
| when | datetime | When the changes were made. |
| who | string | The login name of the user who made the changes. |
| changes | array | An array of Change objects. |

Change object:

| name | type | description |
|----|----|----|
| field_name | string | The name of the bug field that changed, as in [Bug History](bug.md#bug-history), or one of the values listed below. |
| removed | string | The previous value of the field. |
| added | string | The new value of the field. |
| attachment_id | int | The ID of the attachment. Only present for changes to an attachment. |
| comment_id | int | The ID of the comment. Only present for changes to a comment. |
| comment_count | int | The number of the comment on its bug. Only present for changes to a comment. |

Besides bug fields, `field_name` can be:

| field_name | description |
|----|----|
| id | The user filed the bug. `removed` is `(new bug)` and `added` is the current summary of the bug. |
| longdesc | The user made a comment. `comment_id` and `comment_count` identify it; use [Get Comments](comment.md#get-comments) for its text. The description of a bug filed by the user is not listed separately. |
| attachments.description | When `removed` is `(new attachment)`, the user added an attachment and `added` is its description; otherwise the user changed the description of an attachment. |
| comment_tag | The user added or removed tags of a comment. |
| flagtypes.name | The user set, changed or cleared a flag. |

**Errors**

- 50 (Missing Parameter) You did not pass the `who` or `from` parameter.
- 51 (Bad Login Name) You passed a login name in `who` that does not exist.
- 56 (Illegal Date) You passed a `from` or `to` that is not a valid datetime.
- 59 (Date Range Too Large) The period between `from` and `to` is longer than
  365 days.
